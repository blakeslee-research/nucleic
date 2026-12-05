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

    /// Section 3.2, S3 of the second critic. Fails without the `didSet` line (neither store publishes).
    @Test func twoStoresPublishWithoutDroppingEachOther() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        let a = scratch.path("j-a-\(scratch.tag)")
        let b = scratch.path("j-b-\(scratch.tag)")
        let c = scratch.path("j-c-\(scratch.tag)")
        for path in [a, b, c] { try await jMakeRepository(at: path) }
        let first = jMakeStore(transcripts: scratch.path("transcripts-1"))
        let second = jMakeStore(transcripts: scratch.path("transcripts-2"))
        _ = try #require(await first.addProject(name: "J a", rootPath: a, defaultBranch: "main"))
        _ = try #require(await second.addProject(name: "J b", rootPath: b, defaultBranch: "main"))
        #expect(HostGitTrust.current.recordedCommonDirectories.isSuperset(of: [a + "/.git", b + "/.git"]))
        // A later publish by one store keeps the other store's projects.
        _ = try #require(await first.addProject(name: "J c", rootPath: c, defaultBranch: "main"))
        #expect(HostGitTrust.current.recordedCommonDirectories.isSuperset(of: [a + "/.git", b + "/.git", c + "/.git"]))
        withExtendedLifetime((first, second)) {}
    }

    /// Review addition A: a publish never removes a root a container started for the project may still mount. Fails
    /// with a replacing publish (`HostGitTrust.publish` of `make` for the current projects) in place of the merge in
    /// `AppStore+HostGit.swift`, `mergeHostGitTrust()`.
    @Test func removedProjectKeepsItsRootsWhileTheStoreLives() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        let root = scratch.path("j-removed-\(scratch.tag)")
        try await jMakeRepository(at: root)
        let store = jMakeStore(transcripts: scratch.path("transcripts"))
        var project = try #require(await store.addProject(name: "J removed", rootPath: root, defaultBranch: "main"))
        project.sandbox = ProjectSandbox(enabled: true)
        await store.updateProject(project, publishShared: false)
        #expect(HostGitTrust.current.isInsideAgentWritableRoot(root))
        await store.deleteProject(project.id)
        #expect(!store.projects.contains { $0.id == project.id })
        // Its container may still run (the removal tears containers down without waiting): the roots stay.
        #expect(HostGitTrust.current.isInsideAgentWritableRoot(root))
        #expect(HostGitTrust.current.isInsideAgentWritableRoot(root + "/.nucleic/worktrees"))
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

    /// Fails without the pending scope around `detectDefaultBranch` in `addClonedProject`: the probe is refused, its
    /// error swallowed, and the project registered on `main`.
    @Test func clonedControlProjectDetectsDefaultBranch() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        let source = scratch.path("j-clone-src-\(scratch.tag)")
        try await jMakeRepository(at: source, branch: "master")
        let store = jMakeStore(transcripts: scratch.path("transcripts"))
        // The source is a folder on this Mac; a real clone comes from a URL. Only the test override lets the clone
        // itself use the local transport (it needs no location, so no scope).
        let cloned = await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
            await store.addClonedProject(
                name: "J clone", gitURL: source, nucleicControl: true, destinationParent: nil)
        }
        defer { if let cloned { try? FileManager.default.removeItem(atPath: cloned.rootPath) } }
        #expect(store.lastError == nil)
        let project = try #require(cloned)
        #expect(project.isNucleicControlled)
        #expect(project.defaultBranch == "master")
    }

    /// Section 3.7. At the cloner, a local source is refused without the policy "Convert to control" sets and cloned
    /// with it (outside the `.localGitTransport` trait). Through the store (where the container service exists), fails
    /// without `HostGitSpawnPolicy.$current.withValue(.allowingLocalClone)` inside the detached task of
    /// `runCloneIntoControl`: a detached task inherits no task-local.
    @Test func convertToControlLocalCloneStillWorks() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        let source = scratch.path("j-convert-src-\(scratch.tag)")
        try await jMakeRepository(at: source)
        let refused = ProjectCloner.controlBase + "/j-convert-refused-\(scratch.tag)"
        let allowed = ProjectCloner.controlBase + "/j-convert-allowed-\(scratch.tag)"
        defer {
            try? FileManager.default.removeItem(atPath: refused)
            try? FileManager.default.removeItem(atPath: allowed)
        }
        await #expect(throws: (any Error).self) {
            try await ProjectCloner().clone(from: source, into: refused)
        }
        #expect(!FileManager.default.fileExists(atPath: refused))
        try await HostGitSpawnPolicy.$current.withValue(.allowingLocalClone) {
            try await ProjectCloner().clone(from: source, into: allowed)
        }
        #expect(FileManager.default.fileExists(atPath: allowed + "/README.md"))
        #if !os(Linux)
        ContainerServiceSettings.defaults.removeObject(forKey: ContainerServiceSettings.serviceDisabledForTestingKey)
        let store = jMakeStore(transcripts: scratch.path("transcripts"))
        let project = try #require(await store.addProject(name: "J convert", rootPath: source, defaultBranch: "main"))
        let control = await store.cloneProjectIntoControl(project.id)
        defer { if let control { try? FileManager.default.removeItem(atPath: control.rootPath) } }
        #expect(store.lastError == nil)
        let converted = try #require(control)
        #expect(converted.isNucleicControlled)
        #expect(FileManager.default.fileExists(atPath: converted.rootPath + "/README.md"))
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

    /// Fails without the pending scope around `adoptUpstreamRemote` in `runCloneIntoControl`: `remote set-url` is refused
    /// (its error swallowed) and `origin` stays the local folder.
    @Test func convertAdoptsUpstreamRemote() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        ContainerServiceSettings.defaults.removeObject(forKey: ContainerServiceSettings.serviceDisabledForTestingKey)
        let source = scratch.path("j-upstream-\(scratch.tag)")
        try await jMakeRepository(at: source)
        let upstream = "https://example.invalid/j-upstream.git"
        try await NucleicCore.GitRunner().checked(["remote", "add", "origin", upstream], in: source)
        let store = jMakeStore(transcripts: scratch.path("transcripts"))
        let project = try #require(await store.addProject(name: "J upstream", rootPath: source, defaultBranch: "main"))
        let control = await store.cloneProjectIntoControl(project.id)
        defer { if let control { try? FileManager.default.removeItem(atPath: control.rootPath) } }
        #expect(store.lastError == nil)
        let converted = try #require(control)
        // Landing 1b, class T (the observation only): the converted clone lives in the control base, where the app-owned
        // profile shows no remote of the repository, so its `origin` is read with plain git from the clone's own config.
        let origin = try PinPlain.run(["config", "--get", "remote.origin.url"], in: converted.rootPath).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(origin == upstream)
        // S6 (the converted project gets a pin only when its source has one): this source had none, so neither has the
        // converted project (its first network action asks, with the clone's own `origin` as the suggestion).
        #expect(store.originPin(for: converted) == nil, "an address nobody confirmed became a pin")
        HostGitOriginPinRegistry.shared.remove(projectID: converted.id)

        // A source that HAS a pin: the pin is copied, source `converted`, whatever its `origin` says.
        let pinnedSource = scratch.path("j-pinned-upstream-\(scratch.tag)")
        try await jMakeRepository(at: pinnedSource)
        try await NucleicCore.GitRunner().checked(["remote", "add", "origin", upstream], in: pinnedSource)
        let pinnedProject = try #require(
            await store.addProject(name: "J pinned upstream", rootPath: pinnedSource, defaultBranch: "main"))
        let confirmed = "https://example.invalid/j-confirmed.git"
        _ = try #require(await store.recordOriginPin(
            projectID: pinnedProject.id, address: confirmed, source: .confirmed, sourceDeviceID: nil))
        let pinnedControl = await store.cloneProjectIntoControl(pinnedProject.id)
        defer { if let pinnedControl { try? FileManager.default.removeItem(atPath: pinnedControl.rootPath) } }
        let convertedPinned = try #require(pinnedControl)
        let copied = try #require(store.originPin(for: convertedPinned))
        #expect(copied.fetchURL == confirmed && copied.source == .converted)
        HostGitOriginPinRegistry.shared.remove(projectID: convertedPinned.id)
        HostGitOriginPinRegistry.shared.remove(projectID: pinnedProject.id)
    }
    #endif

    /// Section 3.2: the scope trusts the new folder for its call only. With the store's own publishes set aside (an
    /// override that records nothing), `createProject`'s seed commit still succeeds (fails without the scope around
    /// `initRepo`), and a git call into the folder after it is refused.
    @Test func pendingScopeEndsWithTheCall() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        let store = jMakeStore(transcripts: scratch.path("transcripts"))
        let unrecorded = HostGitTrustSnapshot.initial(
            controlBase: ProjectCloner.controlBase, sessionsRoot: NucleicPaths.storageLocations.sessions.path)
        let capture = HostGitLogCapture()
        let created = await HostGitTrust.$override.withValue(unrecorded) {
            await HostGitNotices.$testCapture.withValue(capture) {
                await store.createProject(
                    name: "j-scope-\(scratch.tag)", parentDir: ProjectCloner.controlBase, nucleicControl: false,
                    initGitRepo: true)
            }
        }
        defer { if let created { try? FileManager.default.removeItem(atPath: created.rootPath) } }
        let project = try #require(created)
        #expect(HostGitTrust.pending == nil)
        await HostGitTrust.$override.withValue(unrecorded) {
            await HostGitNotices.$testCapture.withValue(capture) {
                await #expect(throws: HostGitRefusal.self) {
                    try await NucleicCore.GitRunner().run(["rev-parse", "HEAD"], in: project.rootPath)
                }
            }
        }
    }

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

    /// Fails without the key in the augmenter installed by `AppStore.init`: the SDK's root comes only from that output.
    @Test func sdkProfileRootSetOrEmpty() throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        let store = jMakeStore(transcripts: scratch.path("transcripts"))
        let augment = try #require(HydrangeaCore.GitRunner.searchEnvironmentAugmenter)
        let dataRoot = URL(fileURLWithPath: scratch.path("data"), isDirectory: true)
        let expected = dataRoot.appendingPathComponent("host-git", isDirectory: true)
            .appendingPathComponent("sdk", isDirectory: true).path
        let key = "HYDRANGEA_HOSTGIT_PROFILE_ROOT"
        let outside = HostGitTrustSnapshot.initial(
            controlBase: ProjectCloner.controlBase, sessionsRoot: NucleicPaths.storageLocations.sessions.path)
        let exposed = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [scratch.base], exemptCommonDirectories: [])
        NucleicPaths.$testDataRoot.withValue(dataRoot) {
            HostGitTrust.$override.withValue(outside) {
                let output = augment(["PATH": "/usr/bin"])
                #expect(output[key] == expected)
                #expect(output["PATH"] != nil)
            }
            // The data root inside an agent-writable root: empty, so the SDK refuses its profiled calls.
            HostGitTrust.$override.withValue(exposed) {
                #expect(augment([:])[key] == "")
            }
        }
        withExtendedLifetime(store) {}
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
    /// Fails without the guard `!(ContainerServiceSettings.serviceEnabled && project.effectiveSandbox != nil)` in
    /// `prepareStandbyBackend`: past it, the preparation goes on to its first git call, in a folder that holds no
    /// repository here, and throws (and with a repository it would build a container spec over the temporary folder).
    @Test func standbyIsNotPreparedForASandboxedProject() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        ContainerServiceSettings.defaults.removeObject(forKey: ContainerServiceSettings.serviceDisabledForTestingKey)
        #expect(ContainerServiceSettings.serviceEnabled)
        let root = scratch.path("j-standby-\(scratch.tag)")
        try await jMakeRepository(at: root)
        let store = jMakeStore(transcripts: scratch.path("transcripts"))
        let project = Project(
            name: "J standby", rootPath: root, defaultBranch: "main", sandbox: ProjectSandbox(enabled: true),
            createdAt: jNow)
        try await store.database.saveProject(project)
        await store.loadProjects()
        // A peer's chat in that project: a standby candidate here, with a complete transcript mirror.
        let peerSession = SessionID(rawValue: "j-standby-\(scratch.tag)")
        var peer = PeerClient.PeerPresence(
            deviceID: "dev-J", label: "dev-J", kind: .mac, connected: true,
            canAcknowledgeDispatch: true, sessionListReceived: true)
        peer.sessions = [WireSessionSummary(
            sessionID: peerSession, projectID: project.id.rawValue, projectName: project.name,
            backend: .claudeCode, status: .awaitingInput, title: "theirs", branch: "nucleic/theirs",
            lastSeq: 0, diffStat: nil, updatedAt: jNow,
            ownership: SessionOwnership(ownerDeviceID: "dev-J", generation: 1))]
        await store.reconcileResuscitationCandidates(in: [peer])
        _ = try await store.mirrorStore.writeFull(
            peerSession, sourceDeviceID: "dev-J",
            header: SessionHeader(sessionID: peerSession, backend: .claudeCode, worktree: root, createdAt: jNow),
            events: [])
        #expect(store.resuscitationCandidates?[peerSession] != nil)
        #expect(await store.mirrorStore.url(peerSession) != nil)
        let notARepository = scratch.path("not-a-repository")
        try FileManager.default.createDirectory(atPath: notARepository, withIntermediateDirectories: true)
        let identity = AgentPrewarmIdentity(
            sessionID: peerSession, ownerGeneration: 1, workspaceGeneration: 1, transcriptCursor: 0,
            worktree: notARepository, nativePath: "", nativeRevision: "", backendSessionID: "native-1")
        let prepared = try await store.prepareStandbyBackend(identity)
        #expect(prepared == nil)
    }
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

    /// Fails without the body of `hostGitNoticeText` (M3 and F3's sentence for a project that is not Nucleic Control).
    @Test func noticeWordingControlAndNonControl() {
        // Round 6h (RA-4, H3-D159): F3 without "terminal"; M3's command is for the chat's agent.
        let ownTools = " Your own git tools would run programs that this repository's settings and hooks name, and agents "
            + "can change those; that includes a shell prompt that shows the git status of the folder it is in. Don't use "
            + "your own git in this repository."
        // Round 6i (class T): M3's banner route (run in the project's own folder; M67; no "Otherwise check …"), and F3's
        // sentence for Nucleic Control too (T6h-24): every banner that carries F3 now carries it in both cases, and both
        // cases stay pinned word for word.
        let m3 = "Nucleic stopped running git in “Demo”: this chat's worktree no longer points at the project's own "
            + "git folder, so its git settings could come from somewhere else. If you moved the project's folder "
            + "yourself, or the chat's `.git` file was changed, ask the agent of one of this project's chats, working in "
            + "the project's own folder, to run this in its sandbox: `git worktree repair`. The agent runs it inside the "
            + "project's sandbox, not with your rights, so the repository's settings and hooks can't start programs on "
            + "your Mac; what it changes in the repository changes the project's folder on your Mac too. If you moved or "
            + "renamed the chat's own folder, move it back where it was: that repair doesn't find a chat folder that "
            + "moved."   // round 6j (class T): M3'' (T6i-S3)
        func text(_ notice: HostGitNotice, _ name: String = "Demo", controlled: Bool = true) -> String {
            AppStore.hostGitNoticeText(notice, projectName: name, isNucleicControlled: controlled)
        }
        // M3 shows for the refusal codes it is true for; with no code (what the runner posts today) a sentence true for
        // every location refusal shows instead (pointer, `.git` entry that is not a plain file or folder, something in the
        // git folder Nucleic does not accept), which keeps the `git worktree repair` advice and F3's sentence.
        #expect(text(jNotice(.locationRefused, detail: "pointer-mismatch")) == m3 + ownTools)
        // Round 6d (wired through `HostGitNoticeTexts.text`): a `.git` of the wrong kind has its own M3 sentence, which
        // no longer recommends `git worktree repair`.
        let m3Entry = "Nucleic stopped running git in “Demo”: the worktree's .git is neither a regular file nor a folder, "
            + "so its git settings could come from somewhere else. If you made it yourself, replace it with the `.git` "
            + "file or folder git made; otherwise ask the agent of one of this project's chats what put it there."
        #expect(text(jNotice(.locationRefused, detail: "git-entry-not-regular")) == m3Entry + ownTools)
        #expect(text(jNotice(.locationRefused, detail: "git-entry-not-regular"), controlled: false) == m3Entry + ownTools)
        #expect(text(jNotice(.locationRefused, detail: "pointer-mismatch"), controlled: false) == m3 + ownTools)
        let general = text(jNotice(.locationRefused))
        #expect(general != m3)
        #expect(general.hasPrefix("Nucleic stopped running git in “Demo”: either this chat's worktree no longer points"))
        #expect(general.contains("or that git folder holds something Nucleic doesn't accept"))
        // Round 6h (H3-D159): every command is for the chat's agent, right after the fixed lead.
        let lead = HostGitRefusal.agentCommandLead
        #expect(general.contains("\(lead)`git worktree repair`"))
        #expect(text(jNotice(.locationRefused, detail: "no-such-code")) == general)
        #expect(text(jNotice(.locationRefused), controlled: false) == general)
        #expect(general.hasSuffix(ownTools))
        // M5: its quarantine sentence always, F3's sentence outside Nucleic Control; M1 too; M8, M10, M14 never.
        let m5 = text(jNotice(.identityChanged))
        #expect(m5.hasSuffix("Nucleic has stopped running git in this repository until you restart it." + ownTools))
        #expect(text(jNotice(.identityChanged), controlled: false) == m5)
        #expect(text(jNotice(.configRefused, keys: ["core.sshcommand"]), controlled: false).hasSuffix(ownTools))
        for kind in [HostGitNotice.Kind.unsupportedLayout, .indexRefused, .stashGitlink] {
            #expect(!text(jNotice(kind), controlled: false).contains("Your own git tools"))
        }
        // The name only when the project is known; "this repository" otherwise.
        #expect(text(jNotice(.locationRefused), "").hasPrefix("Nucleic stopped running git in this repository: "))
        // M8, corrected in round 6d (T3).
        #expect(text(jNotice(.unsupportedLayout), "  ").hasPrefix(
            "Nucleic didn't run git in this repository: the project folder is a linked worktree"))
        #expect(text(jNotice(.unsupportedLayout)).hasPrefix(
            "Nucleic didn't run git in “Demo”: the project folder is a linked worktree"))
        #expect(!text(jNotice(.unsupportedLayout)).contains("for sandboxed chats"))
        // The variants a detail or the verb selects.
        #expect(text(jNotice(.lfsMissing, verb: "push")).contains("couldn't find git-lfs on this Mac"))
        #expect(text(jNotice(.lfsMissing, detail: "endpoint", verb: "push"))
            .contains("its Git LFS server is not one Nucleic contacts (a folder on this Mac)"))
        #expect(text(jNotice(.indexRefused, detail: "split-index")).contains("\(lead)`git update-index --no-split-index`"))
        // M10's default (round 6g, H3-D142; round 6h, H3-D159): no `git status`; the agent looks at the index in its
        // sandbox, and no terminal is named.
        #expect(text(jNotice(.indexRefused, detail: "no-such-code"))
            == "Nucleic didn't commit or save changes in “Demo”: its git index lists a file outside the project or is in a "
                + "form Nucleic can't check, which agents can cause. Nothing was committed, saved or pushed. Ask the agent "
                + "of one of this project's chats to look at that index.")   // round 6j (class T): no "in its sandbox"
        // The index check posts verb `commit` for a commit, a stash and the carried changes alike, so no index text names
        // a verb: each says "commit or save changes", whatever verb arrives.
        for verb in ["commit", "stash", "merge", "carry", "-"] {
            for detail in [nil, "split-index", "locked", "no-such-code"] as [String?] {
                #expect(text(jNotice(.indexRefused, detail: detail, verb: verb))
                    .hasPrefix("Nucleic didn't commit or save changes in “Demo”: "))
            }
        }
        #expect(text(jNotice(.profileUnavailable, detail: "data-root"))
            .contains("(Nucleic's data folder is inside a sandboxed folder)"))
        #expect(text(jNotice(.profileUnavailable, detail: "excludes-outside")) == text(jNotice(.excludesOutside)))
        // Round 6d (T1): the link text names only the causes that remain; a shared store has its own (M23).
        #expect(text(jNotice(.locationRefused, detail: "link-below-root"))
            .contains("its git folder holds a link, or a file of a kind or name git doesn't write there"))
        #expect(!text(jNotice(.locationRefused, detail: "link-below-root")).contains("shared object store"))
        #expect(text(jNotice(.locationRefused, detail: "shared-object-store")).contains("\(lead)`git repack -a -d`"))
        // Round 6h (H3-D159): M4 gives the safe alternative only.
        #expect(text(jNotice(.localRemote, detail: "origin", verb: "push")).contains("folder on this Mac (origin): that "
            + "folder's own git settings and hooks would run. Use an https or ssh address for this remote."))
        #expect(text(jNotice(.repositoryFilter, detail: "markerf")).contains("own git filter (markerf),"))
        // A merge refused because of submodules: the MERGE sentence of `HostGitRefusal.mergeWithGitlink`, with the name,
        // for its own kind and for the stash kind with a merge verb; the stash sentence only for a stash.
        // Round 6d (R6-5): M14b also covers a gate that could not check for submodules.
        let mergeSentence = "Nucleic didn't merge in “Demo” because it has submodules, or because Nucleic couldn't "
            + "check whether it has any. A merge would run each submodule's own git settings on this Mac, and agents "
            + "can change those. Updating by fast-forward still works. To merge, ask the agent of one of this project's "
            + "chats to do the merge."   // round 6h (H3-D159): the agent's route, M50 gone; round 6j (class T): no "in its sandbox"
        for verb in ["merge", "pull", "-", "commit"] {
            #expect(text(jNotice(.mergeGitlink, verb: verb)) == mergeSentence)
        }
        #expect(text(jNotice(.mergeGitlink), "") == mergeSentence.replacingOccurrences(of: "“Demo”", with: "this repository"))
        #expect(text(jNotice(.stashGitlink, verb: "merge")) == mergeSentence)
        #expect(text(jNotice(.stashGitlink, verb: "pull")) == mergeSentence)
        #expect(text(jNotice(.stashGitlink, verb: "stash")).contains("uncommitted changes"))
        #expect(!text(jNotice(.mergeGitlink)).contains("uncommitted"))
        #expect(text(jNotice(.partialClone, verb: "worktree")).hasPrefix("Nucleic didn't start a new chat in “Demo”"))
    }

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

    /// Review addition E: every kind, with every detail code the parts post (and codes no part posts, paths, URLs),
    /// every verb, both kinds of project, named or not, has a sentence that names no path, hash, URL or host. Fails
    /// without the body of `hostGitNoticeText` (and with a text that passes a detail through unchecked).
    @Test func everyNoticeHasAPlainText() {
        let details: [String?] = [
            nil, "", "endpoint", "split-index", "data-root", "entry-name", "extension", "format", "size", "locked",
            "stash-index", "link-below-root", "pointer-mismatch", "git-entry-not-regular", "excludes-outside", "unreadable-config", "unknown-extension",
            "build-failed", "unwritable-entry", "too-many-filters", "merge-gitlink", "merge-index", "origin", "markerf",
            "no-such-code", "/Users/someone/.ssh/id_ed25519", "../outside", "https://h.example/r.git", "-n",
            String(repeating: "x", count: 41),
        ]
        let verbs = ["-", "commit", "push", "merge", "pull", "init", "clone", "checkout", "worktree", "stash", "rebase"]
        let common = "/Users/someone/code/p/.git"
        let hash = HostGitNotices.repositoryHash(commonDirectory: common)
        for kind in HostGitNotice.Kind.allCases {
            for detail in details {
                for verb in verbs {
                    for controlled in [true, false] {
                        for name in ["Demo", ""] {
                            let notice = HostGitNotice(
                                kind: kind, commonDirectory: common, workTree: "/Users/someone/code/p",
                                redactedKeys: ["core.sshcommand", "credential.https://h.example.helper"], verb: verb,
                                detail: detail)
                            let text = AppStore.hostGitNoticeText(
                                notice, projectName: name, isNucleicControlled: controlled)
                            #expect(text.count > 40)
                            #expect(text.last == ".")
                            // No path may appear. Round 6h (H3-D159): every backticked span right after the agent
                            // lead is removed first.
                            #expect(!HostGitTypesTests.withoutAgentCommandSpans(text).contains("/"))
                            #expect(!text.contains(hash))
                            #expect(!text.contains("someone"))
                            #expect(!text.contains("h.example"))
                        }
                    }
                }
            }
        }
    }

    /// Section 3.10, H3-D19 and H3-D119. Fails without the body of `presentHostGitNotice`: the project found by its
    /// recorded common directory (never by a hash), "this repository" for one no project records, and the deep link to
    /// the chat whose worktree the notice names, set after the message.
    @Test func presentedNoticeNamesTheProjectAndLinksTheChat() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = jMakeStore(transcripts: repo.container + "/transcripts")
        let project = try #require(await store.addProject(name: "J named", rootPath: repo.root, defaultBranch: "main"))
        let id = try await store.createSession(in: project, title: "j", prompt: "")
        let worktree = try #require(await store.sessions(for: project.id).first { $0.id == id }?.worktreePath)
        let notice = HostGitNotice(
            kind: .identityChanged, commonDirectory: jRealPath(repo.root) + "/.git", workTree: jRealPath(worktree),
            redactedKeys: [], verb: "commit", detail: nil)
        store.presentHostGitNotice(notice)
        #expect(store.lastError
            == AppStore.hostGitNoticeText(notice, projectName: "J named", isNucleicControlled: false))
        #expect(await jEventually { store.lastErrorSessionID == id })
        let stranger = HostGitNotice(
            kind: .identityChanged, commonDirectory: "/nowhere/j/.git", workTree: "/nowhere/j", redactedKeys: [],
            verb: "commit", detail: nil)
        store.presentHostGitNotice(stranger)
        #expect(store.lastError?.hasPrefix("Git settings in this repository changed") == true)
        #expect(store.lastErrorSessionID == nil)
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
    /// Item 1. Fails without the stored value after the move in `convertProjectToControl` and the `?? ProjectSandbox()`
    /// in `runCloneIntoControl`: the converted project keeps `sandbox == nil` (the source had none).
    @Test func convertedControlProjectCarriesAStoredSandbox() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        ContainerServiceSettings.defaults.removeObject(forKey: ContainerServiceSettings.serviceDisabledForTestingKey)
        let store = jMakeStore(transcripts: scratch.path("transcripts"))
        // The safe move: the project itself becomes a Control project.
        let moveFolder = "j-conv-move-\(scratch.tag)"
        let moveRoot = scratch.path(moveFolder)
        try await jMakeRepository(at: moveRoot)
        let moving = try #require(await store.addProject(name: "J conv move", rootPath: moveRoot, defaultBranch: "main"))
        defer { try? FileManager.default.removeItem(atPath: ProjectCloner.controlBase + "/" + moveFolder) }
        if !ContainerServiceSettings.sandboxByDefault { #expect(moving.sandbox == nil) }
        await store.convertProjectToControl(moving.id)
        #expect(store.lastError == nil)
        let moved = try #require(store.project(moving.id))
        #expect(moved.isNucleicControlled)
        #expect(moved.sandbox != nil)
        if !ContainerServiceSettings.sandboxByDefault { #expect(moved.sandbox == ProjectSandbox()) }
        let records = try await store.database.loadProjects()
        #expect(records.first { $0.id == moving.id }?.sandbox == moved.sandbox)
        // The copy: a new Control project next to the original.
        let source = scratch.path("j-conv-copy-\(scratch.tag)")
        try await jMakeRepository(at: source)
        let original = try #require(await store.addProject(name: "J conv copy", rootPath: source, defaultBranch: "main"))
        let copy = await store.cloneProjectIntoControl(original.id)
        defer { if let copy { try? FileManager.default.removeItem(atPath: copy.rootPath) } }
        let converted = try #require(copy)
        #expect(converted.isNucleicControlled)
        #expect(converted.sandbox != nil)
    }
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

    /// Item 2(c). Fails without `hostGitSetupRefusalText` or its use in the three flows' error lines: an `init` or a
    /// `clone` the runner refuses showed `HostGitRefusal.description` (the worktree pointer text).
    @Test func refusedInitAndCloneReadAsTheirOwnNotices() {
        let refusal: any Error = HostGitRefusal.location(.pointerMismatch, repositoryHash: nil)
        let initText = AppStore.hostGitNoticeText(
            jNotice(.locationRefused, verb: "init"), projectName: "", isNucleicControlled: true)
        let cloneText = AppStore.hostGitNoticeText(
            jNotice(.locationRefused, verb: "clone"), projectName: "", isNucleicControlled: true)
        #expect(AppStore.hostGitSetupRefusalText(refusal, verb: "init") == initText)
        #expect(AppStore.hostGitSetupRefusalText(refusal, verb: "clone") == cloneText)
        #expect(initText.hasPrefix("Nucleic didn't set up a git repository in this folder"))
        #expect(cloneText.hasPrefix("Nucleic didn't clone into that folder"))
        for text in [initText, cloneText] { #expect(!text.contains("worktree")) }
        // Any other error is left to the caller's own line.
        struct Other: Error {}
        #expect(AppStore.hostGitSetupRefusalText(Other(), verb: "init") == nil)
        #expect(AppStore.hostGitSetupRefusalText(HostGitRefusal.gitLFSMissing, verb: "clone") == nil)
        // Whatever the verb, never a sentence of the wrong call.
        #expect(AppStore.hostGitSetupRefusalText(refusal, verb: "commit") == initText)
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

    /// Fails without `loaded[index].isNucleicControlled` in the pass's `where`: a project outside the control base (the
    /// user's own folder, no stored value) would get a value, in the store and in the database, and would then be a root
    /// of the trust snapshot and non-exempt for good.
    @Test func loadProjectsLeavesAProjectOutsideTheControlBaseAlone() async throws {
        let scratch = try JScratch()
        defer { scratch.remove() }
        let dbPath = scratch.path("nucleic.sqlite")
        let folder = scratch.path("j-own-folder-\(scratch.tag)")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let outside = Project(name: "J own folder", rootPath: folder, defaultBranch: "main", createdAt: jNow)
        #expect(!outside.isNucleicControlled)
        #expect(outside.sandbox == nil)
        let database = try GRDBMetadataStore(path: dbPath)
        try await database.saveProject(outside)
        let store = jMakeStoreOn(database, transcripts: scratch.path("transcripts"))
        await store.loadProjects()
        #expect(store.project(outside.id) != nil)
        #expect(store.project(outside.id)?.sandbox == nil)
        #expect(try await database.loadProjects().first { $0.id == outside.id }?.sandbox == nil)
        #expect(try await GRDBMetadataStore(path: dbPath).loadProjects().first { $0.id == outside.id }?.sandbox == nil)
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
