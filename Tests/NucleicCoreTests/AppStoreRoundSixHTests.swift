// H3 landing 1, round 6h, W5 (.orchestra-notes/h3-6h-w5.md): the set-up leftovers are removed off the main actor (review X,
// X6g-5); a project move refuses a destination inside a folder agents can change (audit AU-5, with the control base's one
// exception), creates its destination exclusively before the copy and never removes a folder it did not make (review Z,
// Z6g-15), no longer stops on git's worktree list and says what it could not relink (Z6g-17), sets its location only
// where the row still names the old place (Z6g-16), and relinks the worktrees outside the project to the original when it
// fails after the repair (Z6g-20 d); a standby registry entry is forgotten at a takeover (Z6g-18); the app's normalised
// remote refuses every scheme URL whose secret the old order could keep (the package's S7-1); a dispatch never creates a
// sandbox value for a project that has none (the rule the restated `adoptsOn` follows).
// Through the store's own entry points. Temporary folders only (`nucleic-tests-6h5-…`, the `GitTestRepo` fixtures, the
// traits' data root and control base); never the user's home, data root, control base or `~/.codex`. Trust, policy and
// hooks are task-local. Every token or password below is an obviously made-up placeholder. Each test names what it fails
// without. POSIX only: links, modes and `realpath`.
#if DEBUG && !os(Windows)
import Foundation
import HydrangeaNode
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

private let w5hNow = Date(timeIntervalSince1970: 1_700_000_000)

// MARK: - X6g-5: leftovers off the main actor

@MainActor
@Suite("H3 round 6h (W5): a set-up's leftover is removed off the main actor", .serialized, .isolatedContainerSettings,
    .hostGitTestTrust)
struct AppStoreRoundSixHSetUpTests {
    #if !os(Linux)
    /// X6g-5: a convert into Nucleic Control cancelled while git clones: after the clone returns, the cancel path removes
    /// the clone's folder by its identity, and that removal (a walk over the whole clone) runs off the main thread: the
    /// DEBUG hook in `removeSetupLeftover` sees `Thread.isMainThread == false`. Fails with the cancel path's call back
    /// inline (`AppStore.removeSetupLeftover(destination, expected: made)` on the main actor in `runCloneIntoControl`):
    /// the hook sees true.
    @Test func aLeftoverIsRemovedOffTheMainThread() async throws {
        let scratch = try W5HScratch()
        defer { scratch.remove() }
        ContainerServiceSettings.defaults.removeObject(forKey: ContainerServiceSettings.serviceDisabledForTestingKey)
        let folder = "w5h-convert-\(scratch.tag)"
        let source = scratch.path(folder)
        try await w5hMakeRepository(at: source)
        try FileManager.default.createDirectory(atPath: ProjectCloner.controlBase, withIntermediateDirectories: true)
        let destination = ProjectCloner.uniqueDestination(parent: ProjectCloner.controlBase, folder: folder)
        defer { try? FileManager.default.removeItem(atPath: destination) }
        let store = w5hStore(transcripts: scratch.path("transcripts"))
        let project = try #require(await store.addProject(name: "w5h convert", rootPath: source, defaultBranch: "main"))
        let seen = W5HFlags()
        let hook: @Sendable (Bool) -> Void = { onMain in seen.append(onMain) }

        let convert = Task { @MainActor in
            await AppStore.SetUpTestHooks.$leftoverThread.withValue(hook) {
                await store.cloneProjectIntoControl(project.id)
            }
        }
        // The destination appears when the clone has started (the staged clone's reservation, or git's own folder):
        // the convert is then past its cancel check before the clone and waits for the detached clone.
        let started = await w5hAwait(seconds: 60) { FileManager.default.fileExists(atPath: destination) }
        try #require(started)
        store.cancelMove(project.id)
        let converted = await convert.value

        #expect(converted == nil)
        #expect(store.lastError?.hasPrefix("Convert canceled") == true)
        #expect(!seen.values.isEmpty)
        #expect(!seen.values.contains(true))
    }
    #endif

    /// Round 6i (review X, X6h-7): another of the five removal sites, `addClonedProject` after a failed save. A clone
    /// outside every root completes; its save then fails (DEBUG `SetUpTestHooks.beforeProjectSave` throws). The clone's
    /// folder is removed by its identity, and that removal runs off the main thread: the DEBUG hook in
    /// `removeSetupLeftover` sees `Thread.isMainThread == false`. No project is registered.
    /// Revert (row i-offmain2): AppStore.swift `addClonedProject`, the save-failure site inline again (`removed =
    /// Self.removeSetupLeftover(destination, expected: made)` on the main actor): the hook sees true.
    @Test func aLeftoverIsRemovedOffTheMainThreadAfterASaveFailure() async throws {
        let scratch = try W5HScratch()
        defer { scratch.remove() }
        let source = scratch.path("w5h-save-\(scratch.tag)")
        try await w5hMakeRepository(at: source)
        let parent = scratch.path("plain")
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let destination = parent + "/" + ProjectCloner.repoFolderName(fromGitURL: source)
        let dataRoot = URL(fileURLWithPath: scratch.path("data"), isDirectory: true)
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        let store = w5hStore(transcripts: scratch.path("transcripts"))
        let seen = W5HFlags()
        let hook: @Sendable (Bool) -> Void = { onMain in seen.append(onMain) }
        let failSave: @Sendable () throws -> Void = { throw CocoaError(.fileWriteUnknown) }

        let project = await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
                await AppStore.SetUpTestHooks.$leftoverThread.withValue(hook) {
                    await AppStore.SetUpTestHooks.$beforeProjectSave.withValue(failSave) {
                        await store.addClonedProject(
                            name: "w5h save", gitURL: source, nucleicControl: false, destinationParent: parent)
                    }
                }
            }
        }

        #expect(project == nil)
        #expect(store.lastError?.hasPrefix("Add project failed:") == true, "\(store.lastError ?? "")")
        #expect(!seen.values.isEmpty)
        #expect(!seen.values.contains(true))
        #expect(!FileManager.default.fileExists(atPath: destination))
        #expect(store.projects.isEmpty)
    }
}

// MARK: - AU-5, Z6g-15, Z6g-16, Z6g-17, Z6g-20 d: a move

@MainActor
@Suite("H3 round 6h (W5): a move refuses agents' folders, reserves its destination and says what it kept", .serialized,
    .isolatedContainerSettings, .hostGitTestTrust)
struct AppStoreRoundSixHMoveTests {
    /// AU-5 (a): a move whose destination lies inside another sandboxed project's folder (an agent-writable root) is
    /// refused before anything is stopped or copied (M55): nothing at the destination, the original intact, the project
    /// where it was. Fails with the guard in `moveProject` removed (the move runs).
    @Test func aMoveIntoAnAgentWritableFolderIsRefused() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = w5hRealPath(repo.root)
        let otherProject = w5hRealPath(repo.container) + "/other-sandboxed"
        try FileManager.default.createDirectory(atPath: otherProject + "/inbox", withIntermediateDirectories: true)
        let store = w5hMoveStore(repo)
        let project = try #require(await store.addProject(name: "w5h agent dir", rootPath: root, defaultBranch: "main"))
        let trust = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [otherProject], exemptCommonDirectories: [])

        await HostGitTrust.$override.withValue(trust) {
            await store.moveProject(project.id, toParent: URL(fileURLWithPath: otherProject + "/inbox"))
        }

        #expect(store.lastError == AppStore.moveIntoAgentFolderText(projectName: "w5h agent dir"))
        #expect(!FileManager.default.fileExists(atPath: otherProject + "/inbox/" + HostPathBytes.lastComponent(root)))
        #expect(FileManager.default.fileExists(atPath: root + "/README.md"))
        #expect(store.project(project.id)?.rootPath == root)
    }

    /// AU-5 (c): the control base's exception is exactly its own folder: a destination one level deeper (inside another
    /// Control project's folder) is refused with M55 like any other agent-writable folder. Fails if the exception is
    /// widened to a prefix test (any destination inside the control base let through).
    @Test func aDestinationDeeperInsideTheControlBaseIsRefused() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = w5hRealPath(repo.root)
        let tag = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
        let controlProject = ProjectCloner.controlBase + "/w5h-control-\(tag)"
        try FileManager.default.createDirectory(atPath: controlProject, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: controlProject) }
        let store = w5hMoveStore(repo)
        let project = try #require(await store.addProject(name: "w5h deeper", rootPath: root, defaultBranch: "main"))
        let trust = HostGitTrustSnapshot.make(
            projects: [], controlBase: ProjectCloner.controlBase, sessionsRoot: w5hRealPath(repo.container) + "/sessions")

        await HostGitTrust.$override.withValue(trust) {
            await store.moveProject(project.id, toParent: URL(fileURLWithPath: controlProject))
        }

        #expect(store.lastError == AppStore.moveIntoAgentFolderText(projectName: "w5h deeper"))
        #expect(!FileManager.default.fileExists(atPath: controlProject + "/" + HostPathBytes.lastComponent(root)))
        #expect(store.project(project.id)?.rootPath == root)
    }

    /// Round 6i (class T: replaces round 6h's `aMoveRightIntoTheControlBaseIsNotRefused`, whose exception is gone; review
    /// Z, Z6h-1 and Z-T1; H3-D179). A convert (the destination's parent is the control base) with the trust snapshot of a
    /// real launch (`HostGitTrustSnapshot.make`: the control base is an agent-writable root) and a data root of its own.
    /// Right before the copy (DEBUG `SetUpTestHooks.beforeMoveCopy`) an agent of a Control chat puts a LINK at
    /// `<control base>/<folder>` to a folder of the user's (`victim`). The copy goes into the app's staging folder, the one
    /// exclusive rename meets the link (`EEXIST`) and moves nothing: the victim stays empty, the convert fails with M69
    /// (`convertDestinationTakenReason`), nothing of the project is left in the staging folder, the project is where it
    /// was and the original intact; the link is left as it is.
    /// Revert (row i-convert): AppStore.swift `moveProject`, `isConvert` forced false with round 6h's control-base
    /// exception back (the convert reserves `<control base>/<folder>` and copies into it BY PATH): the hook replaces the
    /// reserved folder by the link and the copy writes the project into the victim.
    @Test func aConvertIsStagedAndRenamedIntoTheControlBase() async throws {
        let scratch = try W5HScratch()
        defer { scratch.remove() }
        let folder = "w5h-into-control-\(scratch.tag)"
        let root = scratch.path(folder)
        try await w5hMakeRepository(at: root)
        try FileManager.default.createDirectory(atPath: ProjectCloner.controlBase, withIntermediateDirectories: true)
        let newRoot = ProjectCloner.controlBase + "/" + folder
        defer { try? FileManager.default.removeItem(atPath: newRoot) }
        let victim = scratch.path("victim")
        try FileManager.default.createDirectory(atPath: victim, withIntermediateDirectories: true)
        let dataRoot = URL(fileURLWithPath: scratch.path("data"), isDirectory: true)
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        let trust = HostGitTrustSnapshot.make(
            projects: [], controlBase: ProjectCloner.controlBase, sessionsRoot: scratch.path("sessions"))
        let store = w5hStore(transcripts: scratch.path("transcripts"))
        let project = try #require(await store.addProject(name: "w5h into control", rootPath: root, defaultBranch: "main"))
        let plant: @Sendable (String) -> Void = { path in
            try? FileManager.default.removeItem(atPath: path)
            try? FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: victim)
        }

        await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            await HostGitTrust.$override.withValue(trust) {
                await AppStore.SetUpTestHooks.$beforeMoveCopy.withValue(plant) {
                    await store.moveProject(
                        project.id, toParent: URL(fileURLWithPath: ProjectCloner.controlBase, isDirectory: true))
                }
            }
        }

        #expect(try FileManager.default.contentsOfDirectory(atPath: victim).isEmpty, "written through the link")
        #expect(store.lastError == AppStore.convertIntoControlFailedText(
            projectName: "w5h into control", reason: AppStore.convertDestinationTakenReason))
        let staging = w5hRealPath(dataRoot.path) + "/host-git/staging"
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: staging)) ?? []).isEmpty, "left in staging")
        #expect(store.project(project.id)?.rootPath == root)
        #expect(store.project(project.id)?.isNucleicControlled == false)
        #expect(FileManager.default.fileExists(atPath: root + "/README.md"))
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: newRoot)) == victim)
    }

    /// Z6g-15: while the move is in its iCloud step, someone else (the user, a sync client) makes the destination folder
    /// and puts a file in it (the DEBUG hook right before the reservation). The reservation refuses (`EEXIST`), the move
    /// stops with "Move failed; the original was left untouched. …", and NOTHING is removed: the other folder and its
    /// file stay, the original is intact, the project where it was. The text carries no kept-leftover sentence (the
    /// folder is not this move's). Fails with round 6g's order (copy, then the identity taken after the copy threw: the
    /// other folder's, and the clean-up removed it).
    @Test func aDestinationMadeByOthersIsNeverRemoved() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = w5hRealPath(repo.root)
        let destParent = w5hRealPath(repo.container) + "/relocated"
        try FileManager.default.createDirectory(atPath: destParent, withIntermediateDirectories: true)
        let newRoot = destParent + "/" + HostPathBytes.lastComponent(root)
        let store = w5hMoveStore(repo)
        let project = try #require(await store.addProject(name: "w5h taken", rootPath: root, defaultBranch: "main"))
        let plant: @Sendable (String) -> Void = { path in
            try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            try? Data("someone else's\n".utf8).write(to: URL(fileURLWithPath: path + "/theirs.txt"))
        }

        await AppStore.SetUpTestHooks.$beforeMoveReservation.withValue(plant) {
            await store.moveProject(project.id, toParent: URL(fileURLWithPath: destParent))
        }

        let text = try #require(store.lastError)
        #expect(text.hasPrefix("Move failed; the original was left untouched."))
        #expect(!text.contains(HostGitRefusal.setupLeftoverKeptText(path: newRoot)))
        #expect(try String(contentsOfFile: newRoot + "/theirs.txt", encoding: .utf8) == "someone else's\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: newRoot) == ["theirs.txt"])
        #expect(FileManager.default.fileExists(atPath: root + "/README.md"))
        #expect(store.project(project.id)?.rootPath == root)
    }

    /// Z6g-17: git's list is no gate any more. An admin entry whose `gitdir` is not UTF-8 makes git's `-z` list
    /// unreadable; the project has no chat worktree, so nothing else reads the list, and the move completes (no error,
    /// the project at its new place, the original removed). Fails with the listing gate back in `runMove` (round 6g's
    /// `do { listedWorktrees = try await relocator.linkedWorktrees(in: oldRoot) } catch { …M46a… }`): M46a, no move.
    @Test func anUnreadableWorktreeListWithNoChatNoLongerStopsTheMove() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = w5hRealPath(repo.root)
        try w5hPlantUnreadableEntry(root: root, container: repo.container)
        let store = w5hMoveStore(repo)
        let project = try #require(await store.addProject(name: "w5h list", rootPath: root, defaultBranch: "main"))
        let destParent = w5hRealPath(repo.container) + "/relocated"
        try FileManager.default.createDirectory(atPath: destParent, withIntermediateDirectories: true)
        let newRoot = destParent + "/" + HostPathBytes.lastComponent(root)

        await store.moveProject(project.id, toParent: URL(fileURLWithPath: destParent))

        #expect(store.lastError != AppStore.moveListingFailedText(projectName: "w5h list"))
        #expect(store.lastError == nil)
        #expect(store.project(project.id)?.rootPath == newRoot)
        #expect(FileManager.default.fileExists(atPath: newRoot + "/README.md"))
        #expect(!FileManager.default.fileExists(atPath: root))
    }

    /// Z6g-17: a recorded chat whose admin entry in `.git/worktrees` is gone (its `.git` pointer still there) is skipped
    /// by the repair, and the move completes and says so (M46c, count 1). Fails with the M46c lines at the end of
    /// `runMove` removed (no text), and with round 6g's strict repair (the move failed). DEPENDS on W4's
    /// `repairGitSkipping` body (the stub returns no skipped path).
    @Test func aChatWhoseEntryIsGoneIsSkippedAndSaid() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = w5hRealPath(repo.root)
        let chat = root + "/.nucleic/worktrees/w5h-gone"
        try FileManager.default.createDirectory(atPath: root + "/.nucleic/worktrees", withIntermediateDirectories: true)
        _ = try await repo.run(["worktree", "add", "-b", "nucleic/w5h-gone", chat])
        try FileManager.default.removeItem(atPath: root + "/.git/worktrees/w5h-gone")
        // Round 6j (6j-W3, supervisor addendum "title lookup"): a second chat whose entry is gone too, recorded in the
        // OTHER spelling of the same folders (`realpath`'s: `/private/var/…` on macOS, where the first is recorded as
        // `/var/…`).
        let chat2 = root + "/.nucleic/worktrees/w5h-gone-2"
        _ = try await repo.run(["worktree", "add", "-b", "nucleic/w5h-gone-2", chat2])
        try FileManager.default.removeItem(atPath: root + "/.git/worktrees/w5h-gone-2")
        let store = w5hMoveStore(repo)
        let project = try #require(await store.addProject(name: "w5h gone", rootPath: root, defaultBranch: "main"))
        // Round 6i (class T): the chat's folder is recorded in `runMove`'s own spelling of the project's folder
        // (`GitWorktreeManager.canonical`: `/var/…`, not `/private/var/…`). `runMove` names the skipped chat by rewriting
        // its recorded path AFTER the original was removed, and `resolvingSymlinksInPath` of a path that no longer exists
        // keeps `/private` where it was given and keeps `/var` where it was given, so a chat recorded in the other
        // spelling than the root's would not be found by its path (measured on macOS 27.2).
        // Round 6j: `runMove` now rewrites every chat's path while the original exists (`titledNewWorktrees`), so the
        // second chat, recorded in the other spelling, must be named too.
        try await store.database.saveSession(w5hSession(
            "w5h-gone", project: project.id, worktree: GitWorktreeManager.canonical(chat), repo: repo))
        try await store.database.saveSession(w5hSession(
            "w5h-gone-2", project: project.id, worktree: w5hRealPath(chat2), repo: repo))
        let destParent = w5hRealPath(repo.container) + "/relocated"
        try FileManager.default.createDirectory(atPath: destParent, withIntermediateDirectories: true)
        let newRoot = destParent + "/" + HostPathBytes.lastComponent(root)

        await store.moveProject(project.id, toParent: URL(fileURLWithPath: destParent))

        // Round 6i (class T, T6h-19): the text names the chat (M46c'), as `runMove` now passes its title.
        // Round 6j (class T, addendum): both chats, in either order (the two records share their dates).
        // Revert (6j-W3): AppStore.swift `runMove`, the M46c' lookup back to rewriting each session's path after the
        // original was removed (`sessions.filter { … ProjectRelocator.rewrite(path: $0, …) … }`): on macOS the second
        // chat's title is missing.
        let named = [
            AppStore.moveWorktreesNotRelinkedText(newRoot: newRoot, count: 2, chatTitles: ["w5h-gone", "w5h-gone-2"]),
            AppStore.moveWorktreesNotRelinkedText(newRoot: newRoot, count: 2, chatTitles: ["w5h-gone-2", "w5h-gone"]),
        ]
        #expect(named.contains(store.lastError ?? ""), "\(store.lastError ?? "nil")")
        #expect(store.project(project.id)?.rootPath == newRoot)
        #expect(FileManager.default.fileExists(atPath: newRoot + "/README.md"))
    }

    /// Z6g-17 (W5's narrowing, see the report): a chat without a worktree of its own records the project folder itself;
    /// that is the main checkout, not a linked worktree, so it is neither repaired nor said. The move completes with no
    /// text. Fails with the main-checkout filter in `runMove`'s step 1 removed (the repair finds no admin entry for the
    /// project folder: M46c). DEPENDS on W4's `repairGitSkipping` body.
    @Test func aChatInTheProjectFolderIsNotSaidAsSkipped() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = w5hRealPath(repo.root)
        let store = w5hMoveStore(repo)
        let project = try #require(await store.addProject(name: "w5h main", rootPath: root, defaultBranch: "main"))
        try await store.database.saveSession(w5hSession("w5h-main", project: project.id, worktree: root, repo: repo))
        let destParent = w5hRealPath(repo.container) + "/relocated"
        try FileManager.default.createDirectory(atPath: destParent, withIntermediateDirectories: true)
        let newRoot = destParent + "/" + HostPathBytes.lastComponent(root)

        await store.moveProject(project.id, toParent: URL(fileURLWithPath: destParent))

        #expect(store.lastError == nil)
        #expect(store.project(project.id)?.rootPath == newRoot)
    }

    /// Z6g-17: a project folder that is not a plain folder any more (here a file took its place after it was added) gets
    /// its own text (M46d), not the chat folders' (M46b); nothing is copied. Fails with round 6g's text (M46b).
    @Test func anUnopenableProjectFolderSaysSo() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = w5hRealPath(repo.root)
        let store = w5hMoveStore(repo)
        let project = try #require(await store.addProject(name: "w5h file", rootPath: root, defaultBranch: "main"))
        try FileManager.default.moveItem(atPath: root, toPath: root + "-aside")
        try Data("not a folder\n".utf8).write(to: URL(fileURLWithPath: root))
        let destParent = w5hRealPath(repo.container) + "/relocated"
        try FileManager.default.createDirectory(atPath: destParent, withIntermediateDirectories: true)

        await store.moveProject(project.id, toParent: URL(fileURLWithPath: destParent))

        #expect(store.lastError == AppStore.moveFolderNotPlainText(projectName: "w5h file"))
        #expect(store.lastError != AppStore.moveWorktreeNotPlainText(projectName: "w5h file"))
        #expect(!FileManager.default.fileExists(atPath: destParent + "/" + HostPathBytes.lastComponent(root)))
        #expect(try String(contentsOfFile: root, encoding: .utf8) == "not a folder\n")
    }

    /// Z6g-16: the project is removed from Nucleic while it moves (its row deleted in the window after the move's save
    /// and before its reload). The location is not written anywhere, both folders stay, and the text says so (M44c).
    /// Fails with round 6g's unconditional update (no row changed: M44b, "a settings change … put the old place back").
    @Test func aProjectRemovedDuringTheMoveSaysSo() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = w5hRealPath(repo.root)
        let store = w5hMoveStore(repo)
        let project = try #require(await store.addProject(name: "w5h removed", rootPath: root, defaultBranch: "main"))
        let destParent = w5hRealPath(repo.container) + "/relocated"
        try FileManager.default.createDirectory(atPath: destParent, withIntermediateDirectories: true)
        let newRoot = destParent + "/" + HostPathBytes.lastComponent(root)

        let mover = Task { await store.moveProject(project.id, toParent: URL(fileURLWithPath: destParent)) }
        let inWindow = await w5hAwaitMovePhase(store, project.id, "Finishing up…")
        try #require(inWindow)
        try await store.database.deleteProject(id: project.id)
        await mover.value

        // Integration 6c (class T): the move names the original as `runMove` spells it, `GitWorktreeManager.canonical`
        // of the project's root (`resolvingSymlinksInPath`, which drops macOS's `/private`), not the test's `realpath`.
        #expect(store.lastError == AppStore.moveRecordGoneText(
            newRoot: newRoot, oldRoot: GitWorktreeManager.canonical(root)))
        #expect(try await store.database.loadProjects().first { $0.id == project.id } == nil)
        #expect(FileManager.default.fileExists(atPath: root + "/README.md"))
        #expect(FileManager.default.fileExists(atPath: newRoot + "/README.md"))
    }

    /// Z6g-16: a save lands during the move that points the project at a THIRD place (a legitimate re-point, or a
    /// peer's). The row keeps that place, both folders stay, and the text says so (M44d). Fails with the
    /// `AND root_path IN (…)` condition removed from `GRDBMetadataStore.setProjectLocation` (the third place overwritten,
    /// the original removed, no text).
    @Test func aProjectRepointedDuringTheMoveKeepsItsNewPlace() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = w5hRealPath(repo.root)
        let third = w5hRealPath(repo.container) + "/third-place"
        try FileManager.default.createDirectory(atPath: third, withIntermediateDirectories: true)
        let store = w5hMoveStore(repo)
        let project = try #require(await store.addProject(name: "w5h third", rootPath: root, defaultBranch: "main"))
        let destParent = w5hRealPath(repo.container) + "/relocated"
        try FileManager.default.createDirectory(atPath: destParent, withIntermediateDirectories: true)
        let newRoot = destParent + "/" + HostPathBytes.lastComponent(root)

        let mover = Task { await store.moveProject(project.id, toParent: URL(fileURLWithPath: destParent)) }
        let inWindow = await w5hAwaitMovePhase(store, project.id, "Finishing up…")
        try #require(inWindow)
        var repointed = project
        repointed.rootPath = third
        try await store.database.saveProject(repointed)
        await mover.value

        // Integration 6c (class T): the original as `runMove` spells it (see `aProjectRemovedDuringTheMoveSaysSo`).
        #expect(store.lastError == AppStore.moveRecordElsewhereText(
            newRoot: newRoot, oldRoot: GitWorktreeManager.canonical(root)))
        let row = try #require(try await store.database.loadProjects().first { $0.id == project.id })
        #expect(row.rootPath == third)
        #expect(FileManager.default.fileExists(atPath: root + "/README.md"))
        #expect(FileManager.default.fileExists(atPath: newRoot + "/README.md"))
    }

    /// Z6g-20 d: a recorded chat worktree OUTSIDE the project (a custom base) is repaired in place to point at the copy;
    /// then the move fails (the DEBUG hook before the verify throws). Before the copy is removed, the chat is pointed back
    /// at the original: its `.git` names the original's `.git/worktrees/w5h-outside` again, and git works there. Fails
    /// with `relinkOutsideWorktrees()` removed from the repair/verify catch in `runMove` (the chat's `.git` names the
    /// removed copy). DEPENDS on W4's `repairGitSkipping` body (the stub writes nothing, so the pointer never moves).
    @Test func aFailedMoveRelinksOutsideWorktreesToTheOriginal() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = w5hRealPath(repo.root)
        let outsideBase = w5hRealPath(repo.container) + "/outside-base"
        try FileManager.default.createDirectory(atPath: outsideBase, withIntermediateDirectories: true)
        let chat = outsideBase + "/w5h-outside"
        _ = try await repo.run(["worktree", "add", "-b", "nucleic/w5h-outside", chat])
        let store = w5hMoveStore(repo)
        let project = try #require(await store.addProject(name: "w5h outside", rootPath: root, defaultBranch: "main"))
        try await store.database.saveSession(w5hSession("w5h-outside", project: project.id, worktree: chat, repo: repo))
        let destParent = w5hRealPath(repo.container) + "/relocated"
        try FileManager.default.createDirectory(atPath: destParent, withIntermediateDirectories: true)
        let newRoot = destParent + "/" + HostPathBytes.lastComponent(root)
        let failVerify: @Sendable () throws -> Void = { throw CocoaError(.fileWriteUnknown) }

        await AppStore.SetUpTestHooks.$beforeMoveVerify.withValue(failVerify) {
            await store.moveProject(project.id, toParent: URL(fileURLWithPath: destParent))
        }

        #expect(store.lastError?.hasPrefix("Move failed; the original was left untouched.") == true)
        #expect(store.project(project.id)?.rootPath == root)
        #expect(!FileManager.default.fileExists(atPath: newRoot))
        let pointer = try String(contentsOfFile: chat + "/.git", encoding: .utf8)
        #expect(pointer.contains(root + "/.git/worktrees/w5h-outside"))
        #expect(!pointer.contains(newRoot))
        #expect(try await NucleicCore.GitRunner().run(["status", "--porcelain"], in: chat).ok)
    }
}

// MARK: - Z6g-16: the store's statement

@Suite("H3 round 6h (W5): setProjectLocation writes only over the old place")
struct GRDBMetadataStoreRoundSixHTests {
    private func makeProject(root: String = "/repos/w5h-old", base: String? = "/bases/w5h-old") -> Project {
        Project(
            id: .generate(), name: "w5h", rootPath: root, defaultBranch: "main", defaultBackend: .claudeCode,
            worktreeBase: base, setupScript: "make setup", setupPolicy: .warn, createdAt: w5hNow)
    }

    /// A row that names a third place (a re-point that landed during the move) is not overwritten: `.rowElsewhere` with
    /// that place, and the row is unchanged. Fails with `AND root_path IN (…)` removed from the statement.
    @Test func aLocationWrittenElsewhereIsNotOverwritten() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let third = makeProject(root: "/repos/w5h-third", base: "/bases/w5h-third")
        try await store.saveProject(third)
        let update = try await store.setProjectLocation(
            id: third.id, expectedRoots: ["/repos/w5h-old", "/private/repos/w5h-old"], rootPath: "/moved/w5h-new",
            worktreeBase: "/moved/bases/w5h-new", previousWorktreeBase: "/bases/w5h-old")
        #expect(update == .rowElsewhere("/repos/w5h-third"))
        #expect(try await store.loadProjects() == [third])
    }

    /// A worktree base the user changed during the move is kept while the location is written: `.changed`, the new root,
    /// the user's base. Fails with the `CASE WHEN worktree_base IS ? …` replaced by a plain `worktree_base = ?`.
    @Test func aChangedWorktreeBaseIsKept() async throws {
        let store = try GRDBMetadataStore(path: nil)
        var row = makeProject()
        row.worktreeBase = "/bases/w5h-users-own-choice"
        try await store.saveProject(row)
        let update = try await store.setProjectLocation(
            id: row.id, expectedRoots: ["/repos/w5h-old"], rootPath: "/moved/w5h-new",
            worktreeBase: "/moved/bases/w5h-new", previousWorktreeBase: "/bases/w5h-old")
        #expect(update == .changed)
        var expected = row
        expected.rootPath = "/moved/w5h-new"
        #expect(try await store.loadProjects() == [expected])
    }

    /// The comparisons are by bytes (BINARY collation): a row whose place differs from the expected one only in letter
    /// case is another place. A row already at the new place reads `.rowElsewhere(<new place>)` when it is not expected
    /// (the caller then goes on). A pin.
    @Test func theComparisonIsByBytes() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let row = makeProject(root: "/Repos/W5H-Old")
        try await store.saveProject(row)
        #expect(try await store.setProjectLocation(
            id: row.id, expectedRoots: ["/repos/w5h-old"], rootPath: "/moved/w5h-new",
            worktreeBase: nil, previousWorktreeBase: "/bases/w5h-old") == .rowElsewhere("/Repos/W5H-Old"))
        #expect(try await store.loadProjects() == [row])
        #expect(try await store.setProjectLocation(
            id: row.id, expectedRoots: ["/Repos/W5H-Old"], rootPath: "/moved/w5h-new",
            worktreeBase: "/moved/bases/w5h-new", previousWorktreeBase: "/bases/w5h-old") == .changed)
        #expect(try await store.setProjectLocation(
            id: row.id, expectedRoots: ["/Repos/W5H-Old"], rootPath: "/moved/w5h-new",
            worktreeBase: nil, previousWorktreeBase: nil) == .rowElsewhere("/moved/w5h-new"))
        // An empty list of expected places matches nothing.
        #expect(try await store.setProjectLocation(
            id: row.id, expectedRoots: [], rootPath: "/moved/elsewhere",
            worktreeBase: nil, previousWorktreeBase: nil) == .rowElsewhere("/moved/w5h-new"))
    }
}

// MARK: - Z6g-18: a takeover forgets the standby entry

@MainActor
@Suite("H3 round 6h (W5): a takeover makes the standby rollout live", .serialized, .isolatedContainerSettings,
    .hostGitTestTrust)
struct CodexTransferPathRoundSixHTests {
    private static let thread = "01a11dc6-5adf-7b42-be22-7ed16e3e3521"
    private static let honest = "sessions/2026/10/08/rollout-2026-10-08T23-08-21-\(thread).jsonl"

    /// Z6g-18: a standby placement P for session S is recorded; then this Mac takes S over
    /// (`activateTransferredSession(_ session:)`), and P is S's live rollout, appended here. A later standby placement of
    /// P for S (a confused or hostile peer still running a lane for it) is refused (nil) and the live file keeps its
    /// content. Fails with the `forget` call in `activateTransferredSession(_ session:)` removed (the registry still
    /// says this process placed P for S, so the placement is allowed to replace the live rollout).
    @Test func aLiveSessionsRolloutIsNeverReplacedByAStandby() async throws {
        let fixture = try W5HCodexFixture()
        defer { fixture.remove() }
        let store = w5hStore(transcripts: fixture.path("transcripts"))
        let project = try #require(await store.addProject(
            name: "w5h live", rootPath: fixture.project, defaultBranch: "main"))
        let sessionID = SessionID(rawValue: "w5h-live-\(UUID().uuidString.prefix(8).lowercased())")
        let namespace = try #require(UUID(uuidString: project.id.rawValue))
        let staging = await AppStore.CodexHomeTestOverride.$testCodexHome.withValue(fixture.home) {
            await store.standbyStaging(project: namespace, session: sessionID, branch: nil)
        }
        let placement = try #require(staging)
        let first = try #require(placement.nativePlacement(Self.honest))
        try Data("the standby copy\n".utf8).write(to: first.url)
        #expect(CodexStandbyRollouts.shared.placed(path: first.url.path, session: sessionID))

        await store.activateTransferredSession(Session(
            id: sessionID, projectID: project.id, backend: .codex, title: "w5h live", worktreePath: fixture.project,
            transcriptPath: fixture.path("transcripts/w5h-live.jsonl"), createdAt: w5hNow, updatedAt: w5hNow))
        #expect(!CodexStandbyRollouts.shared.placed(path: first.url.path, session: sessionID))
        try Data("the live rollout, appended here\n".utf8).write(to: first.url)

        #expect(placement.nativePlacement(Self.honest) == nil)
        #expect(try String(contentsOf: first.url, encoding: .utf8) == "the live rollout, appended here\n")
    }

    /// `forget(session:)` removes every entry of that session and no other session's (by bytes). A pin.
    @Test func forgetRemovesOnlyThatSessionsEntries() {
        let registry = CodexStandbyRollouts()
        let a = SessionID(rawValue: "w5h-a"), b = SessionID(rawValue: "w5h-b")
        registry.record(path: "/tmp/nucleic-tests-6h5/one", session: a)
        registry.record(path: "/tmp/nucleic-tests-6h5/two", session: a)
        registry.record(path: "/tmp/nucleic-tests-6h5/three", session: b)
        registry.forget(session: a)
        #expect(registry.count == 1)
        #expect(!registry.placed(path: "/tmp/nucleic-tests-6h5/one", session: a))
        #expect(registry.placed(path: "/tmp/nucleic-tests-6h5/three", session: b))
    }
}

// MARK: - The package's S7-1, in the app's copy

@Suite("H3 round 6h (W5): the normalised remote never keeps a byte of a secret")
struct TransferGitRoundSixHTests {
    /// The review's leaking shapes (a password holding `/`, then `?` or `#`, before its `@`): nil, and no output holds a
    /// byte sequence of the placeholder secret. Fails with the `@` check moved back after the cut in
    /// `TransferGitProbe.normalizedRemote` (`guard !path.contains(at)` on the cut path): the first row gives
    /// "user:12/34".
    @Test func aSlashInAPasswordThenAQueryOrFragmentIsNeverKept() {
        // Compared with the lower-cased output.
        let secrets = ["fakepass", "fakehalf", "faketok", "user:12", "12/34", "tok/en"]
        for url in [
            "https://user:12/34?x@forge.test/o/r", "https://user:12/34#x@forge.test/o/r",
            "https://tok/en#x@forge.test/r", "https://tok/en?x@forge.test/r", "ssh://user:12/34?x@host.test/o/r",
            "git://user:12/FAKEPASS?FAKEHALF@host.test/o/r", "https://FAKETOK/FAKEHALF#x@forge.test/o/r",
            "https://user:12/34?a=1#b@forge.test/o/r", "https://user:12/34/more/segments?x@forge.test/o/r",
        ] {
            let got = NucleicCore.TransferGitProbe.normalizedRemote(url)
            #expect(got == nil, "\(url) gave \(got ?? "nil")")
            #expect(NucleicCore.TransferGitProbe.normalizeRemote(url) == "")
            for secret in secrets where got?.contains(secret) == true {
                Issue.record("\(url) kept \(secret)")
            }
        }
    }

    /// An encoded userinfo is dropped whole (up to the authority's last literal `@`): the output is the clean host and
    /// path, never an encoded byte of the secret; a `%` in the host itself refuses. Fails with `0x25` removed from the
    /// forbidden host bytes (the second loop's first row keeps "fake%2fpass%40forge.test").
    @Test func anEncodedUserinfoIsDroppedAndAnEncodedHostRefused() {
        let secrets = ["fakepass", "fakehalf", "%2f", "%40", "%3f", "%23"]
        for url in [
            "https://user:FAKEPASS%2FFAKEHALF@forge.test/o/r", "https://user:FAKEPASS%40FAKEHALF@forge.test/o/r",
            "https://user:FAKEPASS%3FFAKEHALF@forge.test/o/r", "https://user:FAKEPASS%23FAKEHALF@forge.test/o/r",
            "https://user%2F12%3F34%23x:FAKEPASS@forge.test/o/r", "https://user:FAKEPASS%2F%3F%23%40@forge.test/o/r",
        ] {
            let got = NucleicCore.TransferGitProbe.normalizedRemote(url)
            #expect(got == "forge.test/o/r", "\(url) gave \(got ?? "nil")")
            for secret in secrets where got?.contains(secret) == true {
                Issue.record("\(url) kept \(secret)")
            }
        }
        for url in ["https://FAKE%2FPASS%40forge.test/o/r", "https://user%3A12%2F34%3Fx%40forge.test/o/r"] {
            #expect(NucleicCore.TransferGitProbe.normalizedRemote(url) == nil, "\(url)")
        }
    }

    /// The stricter rule is the scheme branch's only: scp-like forms and local paths keep their results (a backslash in a
    /// Windows path, a space in a folder name), and a `file` URL keeps an `@` and a space in its folder names. A pin.
    @Test func theOtherFormsAreUnchanged() {
        let table: [(String, String?)] = [
            ("C:\\repos\\r.git", "c:\\repos\\r"), ("/srv/with space/r.git", "/srv/with space/r"),
            ("git@forge.test:o/r.git", "forge.test/o/r"), ("file:///srv/with@at/r", "/srv/with@at/r"),
            ("file:///srv/with space/r", "/srv/with space/r"), ("https://forge.test:8443/o/r.git", "forge.test:8443/o/r"),
        ]
        for (input, wanted) in table {
            #expect(NucleicCore.TransferGitProbe.normalizedRemote(input) == wanted, "\(input.debugDescription)")
        }
    }
}

// MARK: - The rule the restated `adoptsOn` follows

@MainActor
@Suite("H3 round 6h (W5): a dispatch never creates a sandbox value", .serialized, .isolatedContainerSettings)
struct MeshDispatchSandboxRoundSixHTests {
    /// Since round 6d (H1-5 / delta review 9 F4) a dispatch's "SSH over cloudflared" is adopted only onto a project that
    /// has a stored sandbox value (or a Control project): a project without one gets none, because a stored value makes
    /// its folders agent-writable for Nucleic's git for good. This is why `MeshDispatchCloudflaredAdoptionTests.adoptsOn`
    /// now stores one first (class T, a stale set-up). A pin.
    @Test func aProjectWithoutASandboxGetsNoneFromADispatch() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let database = try GRDBMetadataStore(path: nil)
        let store = AppStore(
            database: database, worktrees: GitWorktreeManager(),
            transcriptsDir: URL(fileURLWithPath: repo.container).appendingPathComponent("transcripts", isDirectory: true)
        ) { _ in
            ScriptedBackend { emitter, _ in emitter.emit(.runFinished(RunFinished(outcome: .completed))) }
        }
        let project = try #require(await store.addProject(name: "w5h plain", rootPath: repo.root, defaultBranch: "main"))
        #expect(project.sandbox == nil)
        let started = await store.startChatAcknowledged(
            StartChatRequest(
                projectID: project.id, message: "go", useWorktree: false, requestID: "w5h-req",
                sshOverCloudflared: true),
            requestID: "w5h-req")
        #expect(started.error == nil)
        #expect(store.project(project.id)?.sandbox == nil)
        #expect(try await database.loadProjects().first { $0.id == project.id }?.sandbox == nil)
    }
}

// MARK: - Helpers

/// A temporary folder in `realpath`'s spelling, named as the round's rule says, removed by the test.
private struct W5HScratch {
    let base: String
    let tag: String

    init() throws {
        tag = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
        let made = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-tests-6h5-\(tag)", isDirectory: true)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        base = w5hRealPath(made.path)
    }

    func path(_ relative: String) -> String { base + "/" + relative }

    func remove() { try? FileManager.default.removeItem(atPath: base) }
}

/// A Codex home and a project folder in a fresh temporary folder (never `~/.codex`).
private struct W5HCodexFixture {
    let base: String
    var home: String { base + "/home/.codex" }
    var project: String { base + "/project" }

    init() throws {
        let made = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-tests-6h5-codex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        base = w5hRealPath(made)
        try FileManager.default.createDirectory(atPath: base + "/home/.codex", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: base + "/project", withIntermediateDirectories: true)
    }

    func path(_ relative: String) -> String { base + "/" + relative }

    func remove() { try? FileManager.default.removeItem(atPath: base) }
}

/// What a `@Sendable` hook saw, in order.
private final class W5HFlags: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [Bool] = []

    func append(_ value: Bool) {
        lock.lock()
        defer { lock.unlock() }
        seen.append(value)
    }

    var values: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }
}

private func w5hRealPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// A repository at `path` on `main` with one commit, made through the app's runner (outside every root).
private func w5hMakeRepository(at path: String) async throws {
    let git = NucleicCore.GitRunner()
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try await git.checked(["init", "-b", "main"], in: path)
    try await git.checked(["config", "user.name", "Nucleic Test"], in: path)
    try await git.checked(["config", "user.email", "test@nucleic.invalid"], in: path)
    try await git.checked(["config", "commit.gpgsign", "false"], in: path)
    try "# w5h\n".write(toFile: path + "/README.md", atomically: true, encoding: .utf8)
    try await git.checked(["add", "-A"], in: path)
    try await git.checked(["commit", "-m", "initial"], in: path)
}

/// An admin entry in `<root>/.git/worktrees` whose `gitdir` holds a byte that is not UTF-8 (git's `-z` list then cannot
/// be read in the form the app checks); it names no recorded chat.
private func w5hPlantUnreadableEntry(root: String, container: String) throws {
    let admin = root + "/.git/worktrees/w5h-bad"
    try FileManager.default.createDirectory(atPath: admin, withIntermediateDirectories: true)
    let gitdir = Array((w5hRealPath(container) + "/w5h-").utf8) + [0xFF] + Array("/.git\n".utf8)
    try Data(gitdir).write(to: URL(fileURLWithPath: admin + "/gitdir"))
    try Data("ref: refs/heads/main\n".utf8).write(to: URL(fileURLWithPath: admin + "/HEAD"))
    try Data("../..\n".utf8).write(to: URL(fileURLWithPath: admin + "/commondir"))
}

/// A chat's session row recording `worktree`.
private func w5hSession(_ name: String, project: ProjectID, worktree: String, repo: GitTestRepo) -> Session {
    Session(
        id: SessionID(rawValue: "\(name)-\(UUID().uuidString.prefix(8).lowercased())"), projectID: project,
        backend: .claudeCode, title: name, worktreePath: worktree, branch: "nucleic/\(name)",
        transcriptPath: repo.container + "/\(name).jsonl", createdAt: w5hNow, updatedAt: w5hNow)
}

/// A store over an in-memory database, with an idle backend.
@MainActor
private func w5hStore(transcripts: String) -> AppStore {
    AppStore(
        database: try! GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(),
        transcriptsDir: URL(fileURLWithPath: transcripts, isDirectory: true)
    ) { _ in ScriptedBackend { _, _ in } }
}

/// A store for a move of `repo`'s project (as the 6g move tests build one), with an idle backend.
@MainActor
private func w5hMoveStore(_ repo: GitTestRepo) -> AppStore {
    AppStore(
        database: try! GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: { w5hNow }),
        transcriptsDir: URL(fileURLWithPath: (repo.container as NSString).appendingPathComponent("transcripts"))
    ) { _ in ScriptedBackend { _, _ in } }
}

/// Polls `condition` every 2 ms until it holds; false after `seconds`.
@MainActor
private func w5hAwait(seconds: Int, _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
    return condition()
}

/// Waits, one main-actor turn at a time, until the move of `id` reports `phase`; false when the move ended first or after
/// 20 seconds (as round 6g's `w5gAwaitMovePhase`: the first look that sees "Finishing up…" finds the move suspended in its
/// reload, after its save and before step 7).
@MainActor
private func w5hAwaitMovePhase(_ store: AppStore, _ id: ProjectID, _ phase: String) async -> Bool {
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
