import Foundation
import Testing

@testable import NucleicCore
#if canImport(Containerization)
// The engine's nested types (`ContainerEngine.ControlPlaneProbe`) are declared in the SDK target it moved to, which a
// file must import to name them (the in-memory engine of the restart tests).
import HydrangeaWorkspacesDarwin
#endif

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Section 3.8 of hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md (part G): the scratch container's mounts. The
/// refusals here come before any file is read.
@Suite("Scratch container mounts: messages and the refusals before any file is read")
struct ScratchContainerMountsMessageTests {
    @Test func agentMessagesNameNoPath() {
        var seen = Set<String>()
        for refusal in ScratchContainerMounts.Refusal.allCases {
            let message = ScratchContainerMounts.agentMessage(refusal)
            #expect(message.hasPrefix("Container not created: "), "\(refusal)")
            #expect(!message.contains("/"), "\(refusal) names a path")
            #expect(!message.contains("~"), "\(refusal) names a path")
            seen.insert(message)
        }
        #expect(seen.count == ScratchContainerMounts.Refusal.allCases.count)
        // M9 as section 3.10 gives it.
        #expect(ScratchContainerMounts.agentMessage(.pointerMismatch)
            == "Container not created: this worktree's git pointer no longer points at the project's own git folder. "
                + "Nucleic mounts only the folders it created for this project.")
    }

    @Test func noParentRefuses() {
        let trust = HostGitTrustSnapshot.initial(
            controlBase: "/nucleic-scratch-tests/control", sessionsRoot: "/nucleic-scratch-tests/sessions")
        // Step 1: no parent spec, nothing is guessed.
        #expect(ScratchContainerMounts.select(
            worktree: "/nucleic-scratch-tests/project/.nucleic/worktrees/s1", parent: nil,
            recordedProjectRoot: "/nucleic-scratch-tests/project", trust: trust)
            == .failure(.noParentContainer))
        // Step 3: a parent whose mounts do not cover the worktree.
        let parent = parentSpec([
            rootMount("/nucleic-scratch-tests/elsewhere"), rootMount("/nucleic-scratch-tests/project"),
        ])
        #expect(ScratchContainerMounts.select(
            worktree: "/nucleic-scratch-tests/other/s1", parent: parent,
            recordedProjectRoot: "/nucleic-scratch-tests/project", trust: trust)
            == .failure(.worktreeNotCovered))
    }
}

#if !os(Windows)
/// Selection (steps 2 to 5) and the check at mount time (step 6), on real repositories in a temporary directory built
/// by `git init` and `git worktree add`. The trust snapshot is built from the test's own projects, control base and
/// sessions root; no container runtime.
@Suite("Scratch container mounts: selection and the check at mount time")
struct ScratchContainerMountsSelectionTests {
    @Test func perSessionLayoutSelectsRootOnly() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.perSessionProject()
        let claudeHome = try fixture.directory("sessions/S1/claude-home")
        let plugins = try fixture.directory("plugins")
        // As `SessionController.containerSpec` mounts a per-session container.
        let parent = parentSpec([
            rootMount(session.root), rootMount(session.worktreeBase), rootMount(claudeHome),
            rootMount(plugins, readOnly: true),
        ])

        let result = ScratchContainerMounts.select(
            worktree: session.worktree, parent: parent, recordedProjectRoot: session.root,
            trust: fixture.snapshot([session.project]))

        #expect(result == .success([rootMount(session.root)]))
        #expect(ScratchContainerMounts.verifyAtMountTime([rootMount(session.root)], worktree: session.worktree) == nil)
    }

    @Test func customWorktreeBaseOutsideRootAdded() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.perSessionProject(worktreeBase: fixture.path("bases"))
        #expect(!session.worktreeBase.hasPrefix(session.root + "/"))
        let claudeHome = try fixture.directory("sessions/S1/claude-home")
        let parent = parentSpec([rootMount(session.root), rootMount(session.worktreeBase), rootMount(claudeHome)])

        let result = ScratchContainerMounts.select(
            worktree: session.worktree, parent: parent, recordedProjectRoot: session.root,
            trust: fixture.snapshot([session.project]))

        #expect(result == .success([rootMount(session.root), rootMount(session.worktreeBase)]))
    }

    @Test func nestedParentMountDropped() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.perSessionProject()
        // The worktree base and the worktree itself lie inside the root: renamable through it, so dropped. The root keeps
        // its `readOnly`.
        let parent = parentSpec([
            rootMount(session.worktreeBase), rootMount(session.worktree), rootMount(session.root, readOnly: true),
        ])

        let result = ScratchContainerMounts.select(
            worktree: session.worktree, parent: parent, recordedProjectRoot: session.root,
            trust: fixture.snapshot([session.project]))

        #expect(result == .success([rootMount(session.root, readOnly: true)]))
    }

    @Test func sharedLayoutSelectsControlBase() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.perSessionProject(root: fixture.control + "/project")
        let plugins = try fixture.directory("plugins")
        // As `SessionController.containerSpec` mounts the shared control container.
        let parent = parentSpec([rootMount(fixture.control), rootMount(fixture.sessions), rootMount(plugins, readOnly: true)])

        let result = ScratchContainerMounts.select(
            worktree: session.worktree, parent: parent, recordedProjectRoot: session.root,
            trust: fixture.snapshot([session.project]))

        #expect(result == .success([rootMount(fixture.control)]))
    }

    @Test func nestedProjectRootRefused() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        // Project B's root inside project A's: a container of A could rename B's root.
        let outer = try await fixture.perSessionProject(root: fixture.path("outer"))
        let inner = try await fixture.perSessionProject(root: outer.root + "/inner")
        let trust = fixture.snapshot([outer.project, inner.project])
        #expect(ScratchContainerMounts.select(
            worktree: inner.worktree, parent: parentSpec([rootMount(inner.root), rootMount(inner.worktreeBase)]),
            recordedProjectRoot: inner.root, trust: trust)
            == .failure(.nestedRoot))

        // A per-session Control project inside the control base.
        let control = try await fixture.perSessionProject(root: fixture.control + "/control-project")
        #expect(ScratchContainerMounts.select(
            worktree: control.worktree, parent: parentSpec([rootMount(control.root), rootMount(control.worktreeBase)]),
            recordedProjectRoot: control.root, trust: fixture.snapshot([control.project]))
            == .failure(.nestedRoot))
    }

    @Test func nestedProjectRootReachedThroughALinkAboveItRefused() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        // Project B's root inside project A's, but B is recorded and mounted by a path that goes through a link above it:
        // `<base>/via` is a link to A's root, so `<base>/via/inner` is `<base>/outer/inner`. The trust snapshot holds B's
        // root in its resolved form (as `/private/var/...` is on macOS), the parent's mount is the lexical form.
        let outer = try await fixture.perSessionProject(root: fixture.path("outer"))
        let inner = try await fixture.perSessionProject(root: outer.root + "/inner")
        let via = fixture.path("via")
        try FileManager.default.createSymbolicLink(atPath: via, withDestinationPath: outer.root)
        let session = fixture.linkedSession(of: inner, replacing: outer.root, with: via)
        #expect(session.root != inner.root)
        let trust = fixture.snapshot([outer.project, session.project])
        #expect(trust.agentWritableRoots.contains(inner.root))

        #expect(fixture.select(session, trust: trust) == .failure(.nestedRoot))
    }

    @Test func rootReachedThroughALinkAboveItIsOfferedAsItsParentNamesIt() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        // The same layout without project A recorded: nothing encloses B, so the selection passes, and the mount offered
        // keeps the lexical form the parent's spec has (the comparison of step 4 does not change what is mounted).
        let outer = try await fixture.perSessionProject(root: fixture.path("outer"))
        let inner = try await fixture.perSessionProject(root: outer.root + "/inner")
        let via = fixture.path("via")
        try FileManager.default.createSymbolicLink(atPath: via, withDestinationPath: outer.root)
        let session = fixture.linkedSession(of: inner, replacing: outer.root, with: via)

        let result = fixture.select(session, trust: fixture.snapshot([session.project]))
        #expect(result == .success([rootMount(session.root)]))
    }

    // H3 fix 4 (.orchestra-notes/h3-g-fix-4.md): coverage is compared in the trust snapshot's spelling on both sides.

    @Test func projectBehindALinkAboveItsRootIsCoveredAsTheParentMountsIt() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        // The user's own link above the project (a folder on another volume linked into the home folder): the project
        // and its worktree are recorded through the link, while the parent's spec mounts the root as
        // `SessionController.containerSpec` does, `GitWorktreeManager.canonical`, which follows the link.
        let real = try await fixture.perSessionProject(root: fixture.path("volume/project"))
        let link = fixture.path("home")
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: fixture.path("volume"))
        let session = fixture.linkedSession(of: real, replacing: fixture.path("volume"), with: link)
        let canonicalRoot = GitWorktreeManager.canonical(session.root)
        let canonicalBase = GitWorktreeManager.canonical(session.worktreeBase)
        #expect(canonicalRoot != session.root)

        let result = ScratchContainerMounts.select(
            worktree: session.worktree, parent: parentSpec([rootMount(canonicalRoot), rootMount(canonicalBase)]),
            recordedProjectRoot: session.root, trust: fixture.snapshot([session.project]))

        // Covered, and offered in the parent's own spelling. Before: `.worktreeNotCovered` (lexical comparison).
        #expect(result == .success([rootMount(canonicalRoot)]))
    }

    @Test func worktreeReplacedByALinkBelowTheRootIsNotCovered() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.perSessionProject()
        let outside = try fixture.directory("outside")
        try FileManager.default.removeItem(atPath: session.worktree)
        try FileManager.default.createSymbolicLink(atPath: session.worktree, withDestinationPath: outside)

        // The walk refuses the link below the root, so nothing covers the worktree; never a pass.
        #expect(fixture.select(session) == .failure(.worktreeNotCovered))
    }

    @Test func dotGitPointerRedirectRefuses() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.perSessionProject()
        // Another repository's linked worktree, recorded nowhere.
        let other = fixture.path("other")
        try await fixture.makeRepository(other)
        let otherWorktree = fixture.path("other-worktree")
        try await fixture.addWorktree(repository: other, at: otherWorktree, branch: "other")
        let otherAdmin = try fixture.admin(of: otherWorktree)
        try "gitdir: \(otherAdmin)\n".write(
            toFile: session.worktree + "/.git", atomically: false, encoding: .utf8)

        #expect(fixture.select(session) == .failure(.pointerMismatch))
    }

    @Test func commondirRedirectRefuses() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.perSessionProject()
        let other = fixture.path("other")
        try await fixture.makeRepository(other)
        let admin = try fixture.admin(of: session.worktree)
        try "\(other)/.git\n".write(toFile: admin + "/commondir", atomically: false, encoding: .utf8)

        #expect(fixture.select(session) == .failure(.pointerMismatch))
    }

    @Test func backLinkMismatchRefuses() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.perSessionProject()
        let admin = try fixture.admin(of: session.worktree)
        let elsewhere = try fixture.directory("elsewhere")
        try "\(elsewhere)/.git\n".write(toFile: admin + "/gitdir", atomically: false, encoding: .utf8)

        #expect(fixture.select(session) == .failure(.pointerMismatch))
    }

    @Test func dotGitReplacedByLinkRefuses() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.perSessionProject()
        let admin = try fixture.admin(of: session.worktree)
        let dotGit = session.worktree + "/.git"
        try FileManager.default.removeItem(atPath: dotGit)
        try FileManager.default.createSymbolicLink(atPath: dotGit, withDestinationPath: admin)

        #expect(fixture.select(session) == .failure(.gitEntryNotRegular))
    }

    @Test func worktreeReplacedByLinkRefusesAtMountTime() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.perSessionProject()
        let mounts = try fixture.select(session).get()
        #expect(ScratchContainerMounts.verifyAtMountTime(mounts, worktree: session.worktree) == nil)

        // Between the selection and the start: the worktree moved, a link left in its place.
        let moved = session.worktreeBase + "/s1-moved"
        try FileManager.default.moveItem(atPath: session.worktree, toPath: moved)
        try FileManager.default.createSymbolicLink(atPath: session.worktree, withDestinationPath: moved)

        #expect(ScratchContainerMounts.verifyAtMountTime(mounts, worktree: session.worktree) == .worktreeMoved)
    }

    @Test func rootReplacedByLinkRefusesAtMountTime() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.perSessionProject()
        let mounts = try fixture.select(session).get()
        #expect(mounts == [rootMount(session.root)])

        let moved = fixture.path("project-moved")
        try FileManager.default.moveItem(atPath: session.root, toPath: moved)
        try FileManager.default.createSymbolicLink(atPath: session.root, withDestinationPath: moved)

        #expect(ScratchContainerMounts.verifyAtMountTime(mounts, worktree: session.worktree) == .rootMoved)
    }

    // H3 fix 5 (.orchestra-notes/h3-g-fix-5.md): the worktree is checked at mount time in the bounded-walk spelling.

    /// A project reached through the user's own link above its root: the parent mounts the root as
    /// `GitWorktreeManager.canonical` spells it, the worktree is recorded through the link.
    /// Protects: `MountPath.isUnmovedDirectoryWalked(worktree, ...)` in `verifyAtMountTime`; with the old
    /// `isUnmovedDirectory(worktree)` the worktree spelled through the link reads `.worktreeMoved`.
    @Test func projectBehindALinkAboveItsRootPassesAtMountTime() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let real = try await fixture.perSessionProject(root: fixture.path("volume/project"))
        try FileManager.default.createSymbolicLink(
            atPath: fixture.path("home"), withDestinationPath: fixture.path("volume"))
        let session = fixture.linkedSession(of: real, replacing: fixture.path("volume"), with: fixture.path("home"))
        let canonicalRoot = GitWorktreeManager.canonical(session.root)
        #expect(canonicalRoot != session.root)
        let trust = fixture.snapshot([session.project])

        let mounts = try ScratchContainerMounts.select(
            worktree: session.worktree,
            parent: parentSpec([rootMount(canonicalRoot), rootMount(GitWorktreeManager.canonical(session.worktreeBase))]),
            recordedProjectRoot: session.root, trust: trust).get()

        #expect(mounts == [rootMount(canonicalRoot)])
        #expect(ScratchContainerMounts.verifyAtMountTime(mounts, worktree: session.worktree, trust: trust) == nil)
    }

    /// The same project, its worktree then replaced by a link to a folder outside: refused.
    /// Protects: the bounded walk's refusal of a link below a root (`HostGitLocationResolver.linkFreePath` in
    /// `isUnmovedDirectoryWalked`); a check that only compared the walk's result with `realpath` would follow the link and pass.
    @Test func worktreeReplacedByALinkBehindALinkAboveTheRootRefusesAtMountTime() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let real = try await fixture.perSessionProject(root: fixture.path("volume/project"))
        try FileManager.default.createSymbolicLink(
            atPath: fixture.path("home"), withDestinationPath: fixture.path("volume"))
        let session = fixture.linkedSession(of: real, replacing: fixture.path("volume"), with: fixture.path("home"))
        let mounts = [rootMount(GitWorktreeManager.canonical(session.root))]
        let trust = fixture.snapshot([session.project])
        #expect(ScratchContainerMounts.verifyAtMountTime(mounts, worktree: session.worktree, trust: trust) == nil)

        let outside = try fixture.directory("outside")
        try FileManager.default.removeItem(atPath: real.worktree)
        try FileManager.default.createSymbolicLink(atPath: real.worktree, withDestinationPath: outside)

        #expect(
            ScratchContainerMounts.verifyAtMountTime(mounts, worktree: session.worktree, trust: trust)
                == .worktreeMoved)
    }

    /// A link planted below the root in the middle of the worktree's path (its base replaced by a link to the moved
    /// base, inside the root), with a snapshot that does not hold the project yet (before a publish): refused.
    /// Protects: the mounts joining the walk's roots (`agentWritableRoots: trust.agentWritableRoots + mountRoots`); without
    /// that line the snapshot has no root around the project, the walk follows the link, and the path passes.
    @Test func linkPlantedBelowTheRootInTheWorktreePathRefusesAtMountTime() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let real = try await fixture.perSessionProject(root: fixture.path("volume/project"))
        try FileManager.default.createSymbolicLink(
            atPath: fixture.path("home"), withDestinationPath: fixture.path("volume"))
        let session = fixture.linkedSession(of: real, replacing: fixture.path("volume"), with: fixture.path("home"))
        let mounts = [rootMount(GitWorktreeManager.canonical(session.root))]
        let unpublished = HostGitTrustSnapshot.initial(controlBase: fixture.control, sessionsRoot: fixture.sessions)
        #expect(!unpublished.isInsideAgentWritableRoot(GitWorktreeManager.canonical(session.root)))
        #expect(ScratchContainerMounts.verifyAtMountTime(mounts, worktree: session.worktree, trust: unpublished) == nil)

        try fixture.replaceByLink(real.worktreeBase)

        #expect(
            ScratchContainerMounts.verifyAtMountTime(mounts, worktree: session.worktree, trust: unpublished)
                == .worktreeMoved)
    }

    @Test func mountRefusedForUnsupportedLayout() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        // The project folder is itself a linked worktree of another repository; the session runs in the root.
        let main = fixture.path("main-repository")
        try await fixture.makeRepository(main)
        let root = fixture.path("linked-project")
        try await fixture.addWorktree(repository: main, at: root, branch: "linked")
        let project = sandboxedProject(root: root)
        let trust = fixture.snapshot([project])

        #expect(HostGitLocationResolver.checkWorkTree(root, trust: trust) == .failure(.unsupportedLayout))
        #expect(ScratchContainerMounts.select(
            worktree: root, parent: parentSpec([rootMount(root)]), recordedProjectRoot: root, trust: trust)
            == .failure(.pointerMismatch))
    }

    @Test func mountRefusedForLinkBelowRoot() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.perSessionProject()
        // A link among the common directory's children (section 3.5.1 step 5a).
        let target = try fixture.directory("lfs-elsewhere")
        try FileManager.default.createSymbolicLink(atPath: session.root + "/.git/lfs", withDestinationPath: target)
        let trust = fixture.snapshot([session.project])

        #expect(HostGitLocationResolver.checkWorkTree(session.worktree, trust: trust) == .failure(.linkBelowRoot))
        #expect(fixture.select(session) == .failure(.pointerMismatch))
    }

    @Test func worktreeWithoutGitEntryMountsParentRootsOnly() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        // A sandboxed folder that is not a repository; the session runs in the root.
        let root = try fixture.directory("plain")
        let claudeHome = try fixture.directory("sessions/S1/claude-home")
        let project = sandboxedProject(root: root)
        let trust = fixture.snapshot([project])

        #expect(HostGitLocationResolver.checkWorkTree(root, trust: trust) == .failure(.noRepository))
        let result = ScratchContainerMounts.select(
            worktree: root, parent: parentSpec([rootMount(root), rootMount(claudeHome)]), recordedProjectRoot: root,
            trust: trust)
        #expect(result == .success([rootMount(root)]))
    }

    @Test func vmShareRootsFirstIsCanonicalProjectRoot() throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let real = try fixture.directory("real-project")
        let linked = fixture.path("linked-project")
        try FileManager.default.createSymbolicLink(atPath: linked, withDestinationPath: real)
        let project = Project(name: "linked", rootPath: linked, defaultBranch: "main")

        let roots = SessionController.vmShareRoots(for: project)

        // H3-D14: the recorded project root for the scratch check is `run.vmShareRoots.first`.
        #expect(roots.first == GitWorktreeManager.canonical(real))
        #expect(roots.first == GitWorktreeManager.canonical(linked))
        #expect(roots.first != linked)
        // The worktree base does not exist yet: it is spelled as `canonical` spells it once it exists (h3-part-J-2,
        // item 3, `canonicalAllowingMissing`), so the expectation is taken after the folder is made.
        try FileManager.default.createDirectory(atPath: project.resolvedWorktreeBase, withIntermediateDirectories: true)
        #expect(roots == [
            GitWorktreeManager.canonical(project.rootPath), GitWorktreeManager.canonical(project.resolvedWorktreeBase),
        ])
        #expect(SessionController.vmShareRoots(for: nil).isEmpty)

        // The registration passes exactly that value to the tool.
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        let tools = try String(
            contentsOf: root.appendingPathComponent("Sources/NucleicCore/Runtime/NucleicPlatformTools.swift"),
            encoding: .utf8)
        #expect(tools.contains("let recordedProjectRoot = run.vmShareRoots.first"))
        #expect(tools.contains("let parentSpec = run.container"))
    }

    // MARK: Every start is checked (part G2)

    // The `exec` operation starts a stopped scratch container again; it repeats the check of the first start (steps 1 to
    // 6), against the parent's spec and the recorded root, before every start. These drive `handleLinuxContainerCall`
    // itself over a real `ContainerManager` and an in-memory engine (no container runtime).

    @Test func restartRefusedWhenWorktreeReplacedByLink() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.perSessionProject()
        let trust = fixture.snapshot([session.project])
        let engine = RestartCheckEngine()
        let manager = ContainerManager(engine: engine)
        let tools = await restartTools(manager: manager, session: restartSession)
        let name = try await createScratch(tools, session: session, trust: trust)
        #expect(await engine.startCount() == 1)
        _ = await scratchCall(tools, .init(op: "stop", name: name), session: session, trust: trust)
        #expect(await !manager.isRunning(name: name))

        // Between the stop and the restart: the worktree moved, a link left in its place.
        let moved = session.worktreeBase + "/s1-moved"
        try FileManager.default.moveItem(atPath: session.worktree, toPath: moved)
        try FileManager.default.createSymbolicLink(atPath: session.worktree, withDestinationPath: moved)

        let reply = await scratchCall(
            tools, .init(op: "exec", name: name, command: "true"), session: session, trust: trust)
        // Step 5's link-free walk or step 6 refuses it, in M9's words; the container is not started.
        expectRefusedWithM9(reply)
        #expect(await engine.startCount() == 1)
        #expect(await engine.execCount() == 0)
        #expect(await !manager.isRunning(name: name))
    }

    @Test func restartRefusedWhenRootReplacedByLink() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.perSessionProject()
        let trust = fixture.snapshot([session.project])
        let engine = RestartCheckEngine()
        let manager = ContainerManager(engine: engine)
        let tools = await restartTools(manager: manager, session: restartSession)
        let name = try await createScratch(tools, session: session, trust: trust)
        _ = await scratchCall(tools, .init(op: "stop", name: name), session: session, trust: trust)

        // Between the stop and the restart: the project root (the one selected root) replaced by a link.
        let moved = fixture.path("project-moved")
        try FileManager.default.moveItem(atPath: session.root, toPath: moved)
        try FileManager.default.createSymbolicLink(atPath: session.root, withDestinationPath: moved)

        let reply = await scratchCall(
            tools, .init(op: "exec", name: name, command: "true"), session: session, trust: trust)
        expectRefusedWithM9(reply)
        #expect(await engine.startCount() == 1)
        #expect(await engine.execCount() == 0)
        #expect(await !manager.isRunning(name: name))
    }

    @Test func restartOfAnUnchangedContainerPasses() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.perSessionProject()
        let engine = RestartCheckEngine()
        let manager = ContainerManager(engine: engine)
        let tools = await restartTools(manager: manager, session: restartSession)
        let name = try await createScratch(tools, session: session, trust: fixture.snapshot([session.project]))
        _ = await scratchCall(
            tools, .init(op: "stop", name: name), session: session, trust: fixture.snapshot([session.project]))
        #expect(await !manager.isRunning(name: name))

        // The app's trust snapshot is rebuilt from the same projects (a relaunch, a republish): the fresh selection
        // equals the stored mounts, so the restart is allowed.
        let rebuilt = fixture.snapshot([session.project])
        let reply = await scratchCall(
            tools, .init(op: "exec", name: name, command: "true"), session: session, trust: rebuilt)
        switch reply {
        case .ran(let code, _, _): #expect(code == 0)
        default: Issue.record("Expected the unchanged container to restart and run, got \(reply)")
        }
        #expect(await engine.startCount() == 2)
        #expect(await engine.execCount() == 1)
        #expect(await manager.isRunning(name: name))
    }

    @Test func runningContainerIsRecheckedBeforeExec() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.perSessionProject()
        let trust = fixture.snapshot([session.project])
        let engine = RestartCheckEngine()
        let manager = ContainerManager(engine: engine)
        let tools = await restartTools(manager: manager, session: restartSession)
        let name = try await createScratch(tools, session: session, trust: trust)
        // Still running: a `stop` or the idle timer could still land between `isRunning` and the start, so the check is
        // not skipped for a running container.
        #expect(await manager.isRunning(name: name))

        let moved = session.worktreeBase + "/s1-moved"
        try FileManager.default.moveItem(atPath: session.worktree, toPath: moved)
        try FileManager.default.createSymbolicLink(atPath: session.worktree, withDestinationPath: moved)

        let reply = await scratchCall(
            tools, .init(op: "exec", name: name, command: "true"), session: session, trust: trust)
        expectRefusedWithM9(reply)
        #expect(await engine.startCount() == 1)
        #expect(await engine.execCount() == 0)
    }

    // The tests above use repositories, so the location step (5) refuses a swap before the check at start time (6) is
    // reached. These two leave step 5 passing, to hold the two lines of `scratchStartRefusalMessage` that the others do not.

    @Test func restartRefusedAtMountTimeWhenPlainFolderRootReplacedByLink() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        // A folder with no repository: step 5 finds nothing to check and passes, also after the swap.
        let session = try fixture.plainFolderSession()
        let trust = fixture.snapshot([session.project])
        let engine = RestartCheckEngine()
        let manager = ContainerManager(engine: engine)
        let tools = await restartTools(manager: manager, session: restartSession)
        let name = try await createScratch(tools, session: session, trust: trust)
        _ = await scratchCall(tools, .init(op: "stop", name: name), session: session, trust: trust)
        #expect(await !manager.isRunning(name: name))
        // Selection still succeeds with the stored mounts, which leaves only the check of step 6 to notice.
        #expect(fixture.select(session, trust: trust) == .success([rootMount(session.root)]))

        try fixture.replaceByLink(session.root)

        #expect(fixture.select(session, trust: trust) == .success([rootMount(session.root)]))
        let reply = await scratchCall(
            tools, .init(op: "exec", name: name, command: "true"), session: session, trust: trust)
        expectRefused(reply, as: .rootMoved)
        #expect(await engine.startCount() == 1)
        #expect(await engine.execCount() == 0)
        #expect(await !manager.isRunning(name: name))
    }

    @Test func restartRefusedWhenParentMountsNoLongerSelectTheStoredOnes() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.perSessionProject()
        let trust = fixture.snapshot([session.project])
        let engine = RestartCheckEngine()
        let manager = ContainerManager(engine: engine)
        let tools = await restartTools(manager: manager, session: restartSession)
        // The parent mounted the folder that holds the project (an ancestor of the root), so the scratch container was
        // created with that one mount.
        let first = parentSpec([rootMount(fixture.base)])
        let name = try await createScratch(tools, session: session, trust: trust, parent: first)
        let stored = try #require(await manager.agentContainerSpecs(for: restartSession).first)
        #expect(stored.mounts == [rootMount(fixture.base)])
        _ = await scratchCall(tools, .init(op: "stop", name: name), session: session, trust: trust)
        #expect(await !manager.isRunning(name: name))

        // The parent's mounts now are the project root and its worktree base: the selection succeeds, with a list that
        // differs from the stored one. Nothing moved, so step 6 alone would pass the stored mounts.
        #expect(fixture.select(session) == .success([rootMount(session.root)]))
        #expect(ScratchContainerMounts.verifyAtMountTime(stored.mounts, worktree: session.worktree) == nil)
        let reply = await scratchCall(
            tools, .init(op: "exec", name: name, command: "true"), session: session, trust: trust)
        expectRefusedWithM9(reply)
        #expect(await engine.startCount() == 1)
        #expect(await engine.execCount() == 0)
        #expect(await !manager.isRunning(name: name))
    }

    // MARK: The monitor's start is checked too (part G3)

    // `nucleic_monitor` with a `container:` argument starts a stopped scratch container through `ensureRunning` with the
    // stored spec, so it repeats the check of `exec` first. The handler is private to the tool host, so these reach it as
    // the agent does: over the tool server's HTTP endpoint, with the monitor and the platform tools registered on it. The
    // server answers on tasks of its own, which do not inherit `HostGitTrust.override`, so the trust snapshot is published
    // under an owner for the length of the call (`withPublishedTrust`): the snapshot that is current, with the test's
    // project merged in, so no root the other tests read disappears while it is published, and the owner's release
    // restores the previous state on every exit path (every path added is unique to the test's folder).

    @Test func monitorArmRefusedWhenWorktreeReplacedByLink() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.perSessionProject()
        let trust = fixture.snapshot([session.project])
        let engine = RestartCheckEngine()
        let manager = ContainerManager(engine: engine)
        let tools = await restartTools(manager: manager, session: restartSession)
        let name = try await createScratch(tools, session: session, trust: trust)
        _ = await scratchCall(tools, .init(op: "stop", name: name), session: session, trust: trust)
        #expect(await !manager.isRunning(name: name))

        // Between the stop and the arm: the worktree moved, a link left in its place.
        let moved = session.worktreeBase + "/s1-moved"
        try FileManager.default.moveItem(atPath: session.worktree, toPath: moved)
        try FileManager.default.createSymbolicLink(atPath: session.worktree, withDestinationPath: moved)

        let reply = try await withPublishedTrust(adding: [session.project]) {
            try await armMonitor(tools, session: session, container: name)
        }
        // Step 5's link-free walk or step 6 refuses it, in M9's words; nothing is started, nothing is armed.
        let variants = Set(ScratchContainerMounts.Refusal.allCases.map(ScratchContainerMounts.agentMessage))
        #expect(variants.contains(reply), "not an M9 variant: \(reply)")
        #expect(await engine.startCount() == 1)
        #expect(await engine.execCount() == 0)
        #expect(await !manager.isRunning(name: name))
        #expect(await !tools.hasArmedMonitors)
    }

    @Test func monitorArmRefusedAtMountTimeWhenPlainFolderRootReplacedByLink() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        // A folder with no repository: step 5 passes before and after the swap, so only step 6 can refuse.
        let session = try fixture.plainFolderSession()
        let trust = fixture.snapshot([session.project])
        let engine = RestartCheckEngine()
        let manager = ContainerManager(engine: engine)
        let tools = await restartTools(manager: manager, session: restartSession)
        let name = try await createScratch(tools, session: session, trust: trust)
        _ = await scratchCall(tools, .init(op: "stop", name: name), session: session, trust: trust)
        #expect(await !manager.isRunning(name: name))

        // The snapshot is published first, as the app's is; the root is swapped while it is.
        let reply = try await withPublishedTrust(adding: [session.project]) { () async throws -> String in
            try fixture.replaceByLink(session.root)
            return try await armMonitor(tools, session: session, container: name)
        }
        #expect(reply == ScratchContainerMounts.agentMessage(.rootMoved))
        #expect(await engine.startCount() == 1)
        #expect(await engine.execCount() == 0)
        #expect(await !manager.isRunning(name: name))
        #expect(await !tools.hasArmedMonitors)
    }

    @Test func monitorArmOnAnUnchangedContainerPasses() async throws {
        let fixture = try ScratchFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.perSessionProject()
        let trust = fixture.snapshot([session.project])
        let engine = RestartCheckEngine()
        let manager = ContainerManager(engine: engine)
        let tools = await restartTools(manager: manager, session: restartSession)
        let name = try await createScratch(tools, session: session, trust: trust)
        _ = await scratchCall(tools, .init(op: "stop", name: name), session: session, trust: trust)
        #expect(await !manager.isRunning(name: name))

        // The app's snapshot with the same project recorded: the fresh selection equals the stored mounts.
        let reply = try await withPublishedTrust(adding: [session.project]) {
            try await armMonitor(tools, session: session, container: name)
        }
        #expect(reply.hasPrefix("Monitor armed (mon-1)"), "not armed: \(reply)")
        #expect(await engine.startCount() == 2)
        #expect(await engine.execCount() == 1)
        // (Not asserted: whether the watch is still armed; the in-memory process has already exited.)
        await tools.teardownMonitors()
    }

    /// Source pin on the scratch container's start. It checks four things, and nothing else:
    ///
    /// 1. `scratchStartRefusalMessage` holds the whole check in order (the selection, the equality with the stored mounts,
    ///    the check at mount time), logs the refusal (LOG10), answers with M9 and starts nothing.
    /// 2. In the two functions that start a scratch container, `handleLinuxContainerCall` (`create` and `exec`) and
    ///    `handleMonitorCall`, each `.ensureRunning(` is preceded, after the previous start, by that check (written out
    ///    for `create`, through the helper for `exec` and the monitor), and the check's result guards a `return`: an
    ///    `if let` whose block returns. A helper call whose result is ignored fails here.
    /// 3. The stored scratch specs are named (`agentContainerSpecs`) only in `NucleicPlatformTools.swift` and in the
    ///    SDK's container manager; in the tool host only by the declaration, `handleLinuxContainerCall`,
    ///    `handleMonitorCall` and `agentContainerName` (an existence test on a name); and the manager's
    ///    `agentContainerSpecs(for:)` is called in `handleLinuxContainerCall` only.
    /// 4. The `ensureRunning(` calls under `Sources` are exactly the known ones (listed in the test): the five starts of a
    ///    `ContainerManager` (the three scratch starts above; `SessionController.preflightContainerMCP`, the run's own
    ///    session container; `ContainerControlPlane.bringUp`, the control-plane bring-up of the run's workspace spec), the
    ///    VM tools' starts in `NucleicPlatformTools.swift` (each in a function that binds a `MacVMManager`), and the calls
    ///    on engines below the manager or on other types (listed by file).
    ///
    /// It does not prove that no other code can start a container (an engine reached by another route, a spec handed to
    /// a closure): a new caller fails 3 or 4 and gets looked at.
    @Test func everyScratchStartIsPrecededByTheCheck() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        let text = try String(
            contentsOf: root.appendingPathComponent("Sources/NucleicCore/Runtime/NucleicPlatformTools.swift"),
            encoding: .utf8)
        let lines = text.components(separatedBy: "\n")
        // The code lines (no comments) of the member function that begins with `prefix`.
        func body(of prefix: String) -> [String]? {
            guard let start = lines.firstIndex(where: { $0.hasPrefix(prefix) }),
                  let end = lines[(start + 1)...].firstIndex(where: { $0 == "    }" })
            else { return nil }
            return lines[start..<end].filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        }
        guard let helper = body(of: "    private func scratchStartRefusalMessage(") else {
            Issue.record("scratchStartRefusalMessage not found")
            return
        }
        // The helper holds the whole check, in order, the refusal's log row and the message; it starts nothing.
        let select = helper.firstIndex { $0.contains("ScratchContainerMounts.select(") }
        let equality = helper.firstIndex { $0.contains("selected != spec.mounts") }
        let verify = helper.firstIndex { $0.contains("ScratchContainerMounts.verifyAtMountTime(spec.mounts") }
        #expect(select != nil && equality != nil && verify != nil, "the helper lacks a step of the check")
        if let select, let equality, let verify { #expect(select < equality && equality < verify) }
        #expect(helper.contains { $0.contains("\"hostgit.mount.refused session=") })
        #expect(helper.contains { $0.contains("ScratchContainerMounts.agentMessage(") })
        #expect(!helper.contains { $0.contains(".ensureRunning(") }, "the helper must not start anything")

        var starts = 0
        for (function, prefix) in [
            ("handleLinuxContainerCall", "    func handleLinuxContainerCall("),
            ("handleMonitorCall", "    private func handleMonitorCall("),
        ] {
            guard let code = body(of: prefix) else {
                Issue.record("\(function) not found")
                continue
            }
            var segment: [String] = []
            for line in code {
                if line.contains(".ensureRunning(") {
                    starts += 1
                    let selected = segment.lastIndex { $0.contains("ScratchContainerMounts.select(") }
                    let verified = segment.lastIndex { $0.contains("ScratchContainerMounts.verifyAtMountTime(") }
                    var written = false
                    if let selected, let verified {
                        written = selected < verified
                            && segment.contains { $0.contains("ScratchContainerMounts.agentMessage(") }
                    }
                    let sharedIndex = segment.lastIndex { $0.contains("scratchStartRefusalMessage(") }
                    #expect(written || sharedIndex != nil, "\(function): start \(starts) has no check before it")
                    // The result is used: the call that closes the check is an `if let` whose block returns.
                    if let guardIndex = sharedIndex ?? verified {
                        let head = segment[guardIndex].trimmingCharacters(in: .whitespaces)
                        #expect(head.hasPrefix("if let "), "\(function): start \(starts): the check's result is not tested")
                        #expect(
                            blockReturns(segment, from: guardIndex),
                            "\(function): start \(starts): the check's refusal does not return")
                    }
                    segment = []
                } else {
                    segment.append(line)
                }
            }
        }
        // `create`, `exec` and the monitor's.
        #expect(starts == 3)

        // The monitor's check follows the lookup of the stored spec and precedes the start.
        if let monitor = body(of: "    private func handleMonitorCall(") {
            let lookup = monitor.firstIndex { $0.contains("agentContainerSpecs[requested]") }
            let check = monitor.firstIndex { $0.contains("scratchStartRefusalMessage(") }
            let start = monitor.firstIndex { $0.contains(".ensureRunning(") }
            #expect(lookup != nil && check != nil && start != nil)
            if let lookup, let check, let start { #expect(lookup < check && check < start) }
            // Its inputs: the stored spec's worktree, the run's parent spec and the run's recorded root.
            let joined = monitor.joined(separator: "\n")
            #expect(joined.contains("hostWorktree: spec.workdir"))
            #expect(joined.contains("parentSpec: ctx.cspec"))
            #expect(joined.contains("recordedProjectRoot: recordedProjectRoot)"))
        }
        // The `exec` branch and the monitor's call the helper (two calls and the declaration).
        #expect(text.components(separatedBy: "scratchStartRefusalMessage(").count - 1 == 3)

        // 3. Where the stored scratch specs are read. Outside the tool host only the SDK's manager names them.
        let toolsFile = "Sources/NucleicCore/Runtime/NucleicPlatformTools.swift"
        let managerFile = "hydrangea/Sources/HydrangeaWorkspaces/Container/ContainerWorkspaceManager.swift"
        var namingSpecs = Set<String>()
        for file in ["Sources", "hydrangea/Sources", "hydrangea/Plugins"].flatMap({ swiftFiles(under: $0, root: root) }) {
            let fileText = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            if codeLines(fileText).contains(where: { $0.contains("agentContainerSpecs") }) { namingSpecs.insert(file) }
        }
        #expect(namingSpecs == [toolsFile, managerFile], "scratch specs are named in: \(namingSpecs.sorted())")
        var owners = Set<String>()
        var managerReads: [String] = []
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//"), trimmed.contains("agentContainerSpecs") else { continue }
            let owner = enclosingMember(of: index, in: lines)?.name ?? "<none>"
            owners.insert(owner)
            if trimmed.contains("agentContainerSpecs(for:") { managerReads.append(owner) }
        }
        // The declaration, the two functions above, and `agentContainerName`, which only asks whether a name is taken.
        #expect(
            owners == ["agentContainerSpecs", "handleLinuxContainerCall", "handleMonitorCall", "agentContainerName"],
            "scratch specs are named in: \(owners.sorted())")
        #expect(managerReads == ["handleLinuxContainerCall"], "the manager's specs are read in: \(managerReads)")

        // 4. The app's `ensureRunning(` calls (not comments, not declarations), by file.
        var found: [String: [String]] = [:]
        for file in swiftFiles(under: "Sources", root: root) where file != toolsFile {
            let fileText = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            for line in codeLines(fileText) where line.contains("ensureRunning(") && !line.contains("func ") {
                found[file, default: []].append(line)
            }
        }
        let known: [String: [String]] = [
            // `ContainerManager` starts of the run's own containers: `SessionController.preflightContainerMCP` (the
            // session container's spec) and `ContainerControlPlane.bringUp` (the control-plane bring-up of the run's
            // workspace spec).
            "Sources/NucleicCore/SessionController.swift": [
                "running = try await containerManager.ensureRunning(container)"
            ],
            "Sources/NucleicCore/Container/ContainerControlPlane.swift": [
                "ensureRunning: { try await manager.ensureRunning($0).name },"
            ],
            // Not the manager's entry: the engine adapter under it, the wslc engine's own restart, the macOS VM manager
            // and its exec provider, the tailnet node, and the two spike executables.
            "Sources/NucleicCore/Container/ContainerManager+Product.swift": [
                "let started = try await base.ensureRunning(spec)"
            ],
            "Sources/NucleicCore/Container/Windows/WslcContainerEngine.swift": [
                "return (try? await ensureRunning(spec)) != nil"
            ],
            "Sources/NucleicCore/MacVM/MacVMManager.swift": ["return try await engine.ensureRunning(spec)"],
            "Sources/NucleicCore/MacVM/MacVMWorkspaceExecProvider.swift": [
                "let started = try await manager.ensureRunning(MacVMSpec(vm))"
            ],
            "Sources/NucleicCore/AppStore.swift": ["try await TailnetNode.shared.ensureRunning(config: config)"],
            // The Antigravity login box: its mounts are Nucleic's own sign-in store folders under the data root,
            // never a project path, and `bringUp` refuses unless each is a real directory (no link) right before
            // this start.
            "Sources/NucleicCore/Antigravity/AntigravityLogin.swift": ["_ = try await manager.ensureRunning(spec())"],
            "Sources/macvm-spike/main.swift": [
                "let (name, ip) = try await engine.ensureRunning(spec)",
                "let (name, ip) = try await engine.ensureRunning(spec)",
            ],
            "Sources/container-spike/main.swift": ["let (name, gateway) = try await engine.ensureRunning(spec)"],
        ]
        for file in Set(found.keys).union(known.keys).sorted() {
            #expect(found[file] == known[file], "ensureRunning( calls in \(file): \(found[file] ?? [])")
        }
        // The tool host: the three scratch starts (monitor, `create`, `exec`, in file order), and the VM tools' starts,
        // each in a function that binds a `MacVMManager` first.
        var scratchStarts: [String] = []
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.contains("ensureRunning("), !trimmed.hasPrefix("//"), !trimmed.contains("func ") else {
                continue
            }
            let member = enclosingMember(of: index, in: lines)
            if let member, ["handleLinuxContainerCall", "handleMonitorCall"].contains(member.name) {
                scratchStarts.append(trimmed)
                continue
            }
            let bindsVMManager = member.map { owner in
                lines[owner.index..<index].contains {
                    $0.contains("= macVMManager") || $0.contains("manager: MacVMManager")
                }
            } ?? false
            #expect(
                bindsVMManager && trimmed == "let (name, _) = try await manager.ensureRunning(spec)",
                "an ensureRunning( in \(member?.name ?? "<none>") is not a VM tool's start: \(trimmed)")
        }
        #expect(scratchStarts == [
            "let result = try? await cm.ensureRunning(cspec)",
            "_ = try await manager.ensureRunning(spec)",
            "_ = try await manager.ensureRunning(spec)  // restart it if it idle-stopped",
        ], "the scratch starts of the tool host: \(scratchStarts)")
    }

    /// The package's two automatic restart triggers (the emergency replacement and the control-plane recovery in the
    /// container manager) restart a container in place from the engine's last spec, with no check of the app. Today they
    /// are aimed only at the run's own workspace, never at a name from the `linux_container` tool; this pins that, so a new
    /// caller that could reach a scratch container fails here and gets looked at. It pins the recovery requests, and the
    /// inputs of the emergency replacement (`generationEvidence(`, `registerContainerAttachedRun(` and the spawn
    /// watchdog's timeouts through their one relay), by the files and calls that feed them.
    @Test func automaticRestartTriggersAreNeverAimedAtAScratchContainer() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        func read(_ relative: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
        }
        func files(under relative: String) -> [String] {
            let base = root.appendingPathComponent(relative)
            guard let walker = FileManager.default.enumerator(atPath: base.path) else { return [] }
            return walker.compactMap { $0 as? String }.filter { $0.hasSuffix(".swift") }.map { relative + "/" + $0 }
        }
        // The call lines (not comments, not declarations) naming `needle`.
        func callLines(_ text: String, _ needle: String) -> [String] {
            text.components(separatedBy: "\n").filter {
                let line = $0.trimmingCharacters(in: .whitespaces)
                return line.contains(needle) && !line.hasPrefix("//") && !line.contains("func ")
            }
        }

        // The agent's tool host never names a trigger.
        let tools = try read("Sources/NucleicCore/Runtime/NucleicPlatformTools.swift")
        for trigger in ["requestControlPlaneRecovery", "requestNetworkRecovery", "requestRecovery("] {
            #expect(!tools.contains(trigger), "NucleicPlatformTools names \(trigger)")
        }

        // The app's callers of the manager's recovery entry points: the workspace adapter, for the workspace it is given,
        // and the host's forwarder.
        var callers: [String: [String]] = [:]
        for file in files(under: "Sources") {
            let text = try read(file)
            for needle in ["requestControlPlaneRecovery(", "requestNetworkRecovery("] {
                let found = callLines(text, needle)
                if !found.isEmpty { callers[file, default: []] += found }
            }
        }
        #expect(
            Set(callers.keys) == [
                "Sources/NucleicCore/Runtime/NucleicWorkspaceExec.swift",
                "Sources/NucleicCore/Container/NucleicWorkspaceHost.swift",
            ], "recovery is requested from: \(callers.keys.sorted())")
        let adapter = callers["Sources/NucleicCore/Runtime/NucleicWorkspaceExec.swift"] ?? []
        #expect(adapter.count == 2)
        #expect(adapter.allSatisfy { $0.contains("name: workspace.name") })

        // The run-side callers of the adapter, each for its run's own workspace: the Claude backend's spawn diagnostic
        // (control plane), and the Codex backend's DNS-failure report (network; fix round 6c, G11: it predates the pin).
        // The network recovery is aimed at the run's workspace by name (its DNS probe); its reset stops every live VM and
        // restarts none (`resetNetwork` in each engine), so a scratch container's next start is still the tool host's own.
        var requesters: [String] = []
        for file in files(under: "hydrangea/Plugins") + files(under: "hydrangea/Sources/HydrangeaRuntime") {
            if !callLines(try read(file), ".requestRecovery(").isEmpty { requesters.append(file) }
        }
        #expect(
            requesters.sorted() == [
                "hydrangea/Plugins/HydrangeaPluginClaude/ClaudeCodeBackend.swift",
                "hydrangea/Plugins/HydrangeaPluginCodex/CodexAppServerBackend.swift",
            ], "\(requesters)")
        let backend = try read("hydrangea/Plugins/HydrangeaPluginClaude/ClaudeCodeBackend.swift")
        #expect(
            callLines(backend, ".requestRecovery(").map { $0.trimmingCharacters(in: .whitespaces) }
                == ["await workspaces.requestRecovery(workspace, .controlPlane)"])
        #expect(backend.contains("let workspace = runWorkspace"))
        let codex = try read("hydrangea/Plugins/HydrangeaPluginCodex/CodexAppServerBackend.swift")
        #expect(
            callLines(codex, ".requestRecovery(").map { $0.trimmingCharacters(in: .whitespaces) }
                == ["await workspaces.requestRecovery("])
        #expect(codex.contains("let workspaces = runWorkspaces, let workspace = runWorkspace\n"))
        #expect(codex.contains("await workspaces.requestRecovery(\n                            workspace, .network(hostname: \"chatgpt.com\"))"))
        // `runWorkspace` is only ever the workspace this run prepared from its own container spec, or nothing.
        #expect(
            callLines(codex, "runWorkspace = ").map { $0.trimmingCharacters(in: .whitespaces) }
                == ["runWorkspace = workspace", "runWorkspace = nil"])
        #expect(codex.contains(
            "let workspace = try await workspaces.prepare(\n                    .container(cspec), session: run.sessionID, endpoint: lease)"))

        // The emergency replacement's three inputs, besides the recovery requests above: the generation evidence, the
        // registration of a run attached to a container (its probes), and the spawn watchdog's timeouts (the quorum).
        let everywhere = files(under: "Sources") + files(under: "hydrangea/Sources") + files(under: "hydrangea/Plugins")
        var evidenceCallers: [String] = []
        var registrars: [String: [String]] = [:]
        var publishers: [String] = []
        var spawnAttempts: [String: [String]] = [:]
        var timeoutReaders: [String] = []
        for file in everywhere {
            let text = try read(file)
            if !callLines(text, "generationEvidence(").isEmpty { evidenceCallers.append(file) }
            let registered = callLines(text, ".registerContainerAttachedRun(")
            if !registered.isEmpty { registrars[file] = registered }
            if !callLines(text, "SpawnAttemptPhaseTimeoutEvents.shared.publish(").isEmpty { publishers.append(file) }
            let attempts = callLines(text, "SpawnAttempt(")
            if !attempts.isEmpty { spawnAttempts[file] = attempts }
            if !callLines(text, "SpawnAttemptPhaseTimeoutEvents.shared.stream(").isEmpty { timeoutReaders.append(file) }
        }
        // `generationEvidence(` has no caller at all today (it is public API of the manager and nothing in the app, the
        // plugins or the SDK's own sources calls it): a new caller may name a scratch container.
        #expect(evidenceCallers.isEmpty, "generationEvidence( is called from: \(evidenceCallers)")
        // `registerContainerAttachedRun(` has one caller, the workspace adapter's `attach`, for the lease's own workspace.
        let adapterFile = "Sources/NucleicCore/Runtime/NucleicWorkspaceExec.swift"
        #expect(Set(registrars.keys) == [adapterFile], "registerContainerAttachedRun( is called from: \(registrars.keys.sorted())")
        #expect(registrars[adapterFile]?.count == 1)
        let adapterSource = try read(adapterFile)
        if let call = adapterSource.range(of: ".registerContainerAttachedRun(") {
            let arguments = adapterSource[call.upperBound...].prefix(160)
            #expect(arguments.contains("containerName: lease.workspace.name"), "the registration is not for the lease's workspace")
        }
        // The spawn timeouts: published only by the Claude backend, for an attempt made on `run.container`'s own name (the
        // one `SpawnAttempt(` construction); read only by the host's relay, which forwards the event's own container name.
        let backendFile = "hydrangea/Plugins/HydrangeaPluginClaude/ClaudeCodeBackend.swift"
        #expect(Set(publishers) == [backendFile], "spawn timeouts are published from: \(publishers)")
        #expect(Set(spawnAttempts.keys) == [backendFile], "SpawnAttempt( is made in: \(spawnAttempts.keys.sorted())")
        #expect(spawnAttempts[backendFile]?.count == 1)
        #expect(backend.contains("let attempt = SpawnAttempt(containerName: cspec.name, log: backendHost.log)"))
        #expect(backend.contains("if containerized, let cspec = run.container {"))
        let hostFile = "Sources/NucleicCore/Container/NucleicWorkspaceHost.swift"
        #expect(timeoutReaders == [hostFile], "spawn timeouts are read in: \(timeoutReaders)")
        let host = try read(hostFile)
        #expect(host.contains("containerName: event.containerName"))
    }
}
#endif

/// The gate's git directory is the project's recorded one, never what the worktree's `.git` file names (section 3.8,
/// "Also in this part"). Goes through `AppStore` and a real worktree, so through `WorktreeManager.create` and `GitRunner`.
@MainActor
@Suite("Scratch container mounts: the gate's git directory, through AppStore", .serialized, .isolatedContainerSettings)
struct ScratchContainerMountsGateTests {
    @Test func gateGitDirIsRecordedRoot() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: now),
            transcriptsDir: URL(fileURLWithPath: repo.container).appendingPathComponent("transcripts"),
            now: now,
            backendFactory: { _ in
                ScriptedBackend { emitter, _ in
                    emitter.emit(.runFinished(RunFinished(outcome: .completed)))
                }
            })
        let project = try #require(await store.addProject(
            name: "gate-git-dir", rootPath: repo.root, defaultBranch: "main"))
        let session = try await store.createSession(in: project, title: "gate", prompt: "", startRun: false)
        let expected = GitWorktreeManager.canonical(repo.root) + "/.git"

        let info = try #require(await store.hydrangeaGateSessionInfo(session))
        let worktree = try #require(info.worktree)
        #expect(worktree != GitWorktreeManager.canonical(repo.root))
        #expect(info.gitDir == expected)

        // The worktree's `.git` file is agent-writable: pointing it elsewhere changes nothing.
        let decoy = (repo.container as NSString).appendingPathComponent("decoy/.git/worktrees/w")
        try "gitdir: \(decoy)\n".write(
            toFile: (worktree as NSString).appendingPathComponent(".git"), atomically: false, encoding: .utf8)
        let again = try #require(await store.hydrangeaGateSessionInfo(session))
        #expect(again.gitDir == expected)
    }
}

// MARK: - Private helpers

private func rootMount(_ path: String, readOnly: Bool = false) -> ContainerSpec.Mount {
    ContainerSpec.Mount(host: path, container: path, readOnly: readOnly)
}

private func parentSpec(_ mounts: [ContainerSpec.Mount]) -> ContainerSpec {
    ContainerSpec(
        name: "nucleic-scratch-parent", image: "test-image", mounts: mounts, workdir: "/", env: [:],
        idleTimeout: 60, agentHomeStaging: "", agentHomeWritable: "")
}

private func sandboxedProject(root: String, worktreeBase: String? = nil) -> Project {
    Project(
        name: "scratch", rootPath: root, defaultBranch: "main", worktreeBase: worktreeBase,
        sandbox: ProjectSandbox(enabled: true))
}

#if !os(Windows)
private enum ScratchFixtureError: Error {
    case noPointer
}

/// A sandboxed project with one session worktree.
private struct ScratchSession {
    let project: Project
    let root: String
    let worktreeBase: String
    let worktree: String
}

/// A temporary directory, resolved with `realpath` (so `/var` on macOS reads `/private/var`, as git writes it), with
/// a control base and a sessions root of its own.
private final class ScratchFixture {
    let base: String
    let control: String
    let sessions: String
    private let git = GitRunner()

    init() throws {
        let made = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-scratch-mounts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        base = Self.resolved(made)
        control = base + "/control"
        sessions = base + "/sessions"
        try FileManager.default.createDirectory(atPath: control, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: sessions, withIntermediateDirectories: true)
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: base)
    }

    func path(_ relative: String) -> String {
        base + "/" + relative
    }

    /// Creates `<base>/<relative>` and returns it.
    func directory(_ relative: String) throws -> String {
        let path = path(relative)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func snapshot(_ projects: [Project]) -> HostGitTrustSnapshot {
        HostGitTrustSnapshot.make(projects: projects, controlBase: control, sessionsRoot: sessions)
    }

    func makeRepository(_ root: String) async throws {
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        _ = try await git.checked(["init", "-b", "main"], in: root)
        _ = try await git.checked(["config", "user.name", "Nucleic Test"], in: root)
        _ = try await git.checked(["config", "user.email", "test@nucleic.invalid"], in: root)
        _ = try await git.checked(["config", "commit.gpgsign", "false"], in: root)
        try "# scratch mounts\n".write(toFile: root + "/README.md", atomically: true, encoding: .utf8)
        _ = try await git.checked(["add", "-A"], in: root)
        _ = try await git.checked(["commit", "-m", "initial"], in: root)
    }

    func addWorktree(repository: String, at path: String, branch: String) async throws {
        _ = try await git.checked(["worktree", "add", "-b", branch, path, "main"], in: repository)
    }

    /// The admin directory a worktree's `.git` file names.
    func admin(of worktree: String) throws -> String {
        let contents = try String(contentsOfFile: worktree + "/.git", encoding: .utf8)
        guard let admin = GitDirResolver.parseGitdirPointer(contents, relativeTo: worktree) else {
            throw ScratchFixtureError.noPointer
        }
        return admin
    }

    /// A sandboxed repository at `root` (default `<base>/project`) with the session worktree `<worktree base>/s1`.
    func perSessionProject(root: String? = nil, worktreeBase: String? = nil) async throws -> ScratchSession {
        let root = root ?? path("project")
        try await makeRepository(root)
        let project = sandboxedProject(root: root, worktreeBase: worktreeBase)
        let base = project.resolvedWorktreeBase
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        let worktree = base + "/s1"
        try await addWorktree(repository: root, at: worktree, branch: "s1-\(UUID().uuidString.prefix(8))")
        return ScratchSession(project: project, root: root, worktreeBase: base, worktree: worktree)
    }

    /// A sandboxed folder that is not a repository, which is also the session's worktree (`<base>/plain-project`): the
    /// location step has no pointer to check there, so the check of the mounts at start time is what can refuse it.
    func plainFolderSession() throws -> ScratchSession {
        let root = try directory("plain-project")
        let project = sandboxedProject(root: root)
        return ScratchSession(project: project, root: root, worktreeBase: project.resolvedWorktreeBase, worktree: root)
    }

    /// The same session reached through a link: every path of `session` below `prefix` is spelled below `link` instead
    /// (the link points at `prefix`). The project is recorded under that spelling, as a user could have added it.
    func linkedSession(of session: ScratchSession, replacing prefix: String, with link: String) -> ScratchSession {
        func swapped(_ path: String) -> String { link + String(path.dropFirst(prefix.count)) }
        let project = sandboxedProject(root: swapped(session.root))
        return ScratchSession(
            project: project, root: project.rootPath, worktreeBase: project.resolvedWorktreeBase,
            worktree: swapped(session.worktree))
    }

    /// Moves `path` to `<path>-moved` and leaves a link at `path` pointing there: the swap an agent could make.
    func replaceByLink(_ path: String) throws {
        let moved = path + "-moved"
        try FileManager.default.moveItem(atPath: path, toPath: moved)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: moved)
    }

    /// `select` for a session in the per-session layout, with its project as the only one recorded (or under `trust`).
    func select(
        _ session: ScratchSession, trust: HostGitTrustSnapshot? = nil
    ) -> Result<[ContainerSpec.Mount], ScratchContainerMounts.Refusal> {
        ScratchContainerMounts.select(
            worktree: session.worktree, parent: parentSpec([rootMount(session.root), rootMount(session.worktreeBase)]),
            recordedProjectRoot: session.root, trust: trust ?? snapshot([session.project]))
    }

    private static func resolved(_ path: String) -> String {
        guard let pointer = realpath(path, nil) else { return path }
        defer { free(pointer) }
        return String(cString: pointer)
    }
}

// MARK: Source pin helpers

/// The Swift files below `relative` (a folder of the repository at `root`), as paths relative to `root`.
private func swiftFiles(under relative: String, root: URL) -> [String] {
    guard let walker = FileManager.default.enumerator(atPath: root.appendingPathComponent(relative).path) else {
        return []
    }
    return walker.compactMap { $0 as? String }.filter { $0.hasSuffix(".swift") }.map { relative + "/" + $0 }
}

/// The trimmed lines of `text` that are code: not blank and not a `//` comment.
private func codeLines(_ text: String) -> [String] {
    text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty && !$0.hasPrefix("//") }
}

/// The member declaration (`func`, `var` or `let` at one level of indent, any modifiers before it) that holds
/// `lines[index]`, or that line itself when it is one: its line and its name.
private func enclosingMember(of index: Int, in lines: [String]) -> (index: Int, name: String)? {
    guard let regex = try? NSRegularExpression(pattern: #"^    (?:[a-z]+ )*(?:func|var|let) ([A-Za-z0-9_]+)"#) else {
        return nil
    }
    var candidate = index
    while candidate >= 0 {
        let line = lines[candidate]
        if let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
           let name = Range(match.range(at: 1), in: line) {
            return (candidate, String(line[name]))
        }
        candidate -= 1
    }
    return nil
}

/// True when the braced block that opens at or after `lines[start]` has a `return` as one of its own statements (not in a
/// block nested in it).
private func blockReturns(_ lines: [String], from start: Int) -> Bool {
    var depth = 0
    var opened = false
    for line in lines[start...] {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if opened, depth == 1, trimmed.hasPrefix("return") { return true }
        depth += trimmed.filter { $0 == "{" }.count - trimmed.filter { $0 == "}" }.count
        if depth > 0 { opened = true }
        if opened, depth <= 0 { return false }
    }
    return false
}

/// The session of the restart tests; each test has its own manager, so they share no container.
private let restartSession = SessionID(rawValue: "5C2A7C11-0000-4000-8000-000000000062")

/// The tool host the restart tests drive, configured as a provider runtime configures it.
private func restartTools(manager: ContainerManager, session: SessionID) async -> NucleicPlatformTools {
    let tools = NucleicPlatformTools(
        configuration: NucleicPlatformToolConfiguration(ClaudeCodeBackend.Configuration()),
        processHost: ProcessHost(), containerManager: manager, macVMManager: nil,
        conflictCoordinator: nil, approvals: ApprovalCoordinator(),
        emit: { _, _ in }, cancelRun: {}, shellReport: { _ in })
    await tools.configure(sessionID: session, autoApprove: false, eventSink: { _, _ in })
    return tools
}

/// One `linux_container` call for `session`, as the registration passes it: the parent mounts the project root and the
/// worktree base (the per-session layout), the recorded root is the project root; `trust` stands for the app's snapshot.
private func scratchCall(
    _ tools: NucleicPlatformTools, _ call: MCPApprovalServer.ContainerToolCall, session: ScratchSession,
    trust: HostGitTrustSnapshot, parent: ContainerSpec? = nil
) async -> MCPApprovalServer.ContainerToolReply {
    await HostGitTrust.$override.withValue(trust) {
        await tools.handleLinuxContainerCall(
            call, defaultImage: "test-image", hostWorktree: session.worktree,
            parentSpec: parent ?? parentSpec([rootMount(session.root), rootMount(session.worktreeBase)]),
            recordedProjectRoot: session.root)
    }
}

private enum RestartCheckFailure: Error {
    case notCreated
}

/// `create`, which must pass; returns the container's name.
private func createScratch(
    _ tools: NucleicPlatformTools, session: ScratchSession, trust: HostGitTrustSnapshot,
    parent: ContainerSpec? = nil
) async throws -> String {
    let reply = await scratchCall(
        tools, .init(op: "create", name: "build"), session: session, trust: trust, parent: parent)
    guard case .ok(let name, _, _) = reply else {
        Issue.record("Expected the scratch container to be created, got \(reply)")
        throw RestartCheckFailure.notCreated
    }
    return name
}

/// The refusal of a start: M9 or one of its variants, which name no path.
private func expectRefusedWithM9(
    _ reply: MCPApprovalServer.ContainerToolReply, sourceLocation: SourceLocation = #_sourceLocation
) {
    let variants = Set(ScratchContainerMounts.Refusal.allCases.map(ScratchContainerMounts.agentMessage))
    guard case .denied(let message) = reply else {
        Issue.record("Expected the start to be refused, got \(reply)", sourceLocation: sourceLocation)
        return
    }
    #expect(variants.contains(message), "not an M9 variant: \(message)", sourceLocation: sourceLocation)
}

/// The refusal of a start with exactly `refusal`'s message.
private func expectRefused(
    _ reply: MCPApprovalServer.ContainerToolReply, as refusal: ScratchContainerMounts.Refusal,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    guard case .denied(let message) = reply else {
        Issue.record("Expected the start to be refused, got \(reply)", sourceLocation: sourceLocation)
        return
    }
    #expect(
        message == ScratchContainerMounts.agentMessage(refusal), "not the message of \(refusal)",
        sourceLocation: sourceLocation)
}

/// A container engine in memory: counts the starts it is asked for and hands back finished processes. No container
/// runtime.
private actor RestartCheckEngine: SandboxEngine {
    private var running: Set<String> = []
    private var starts = 0
    private var executions = 0

    func startCount() -> Int { starts }
    func execCount() -> Int { executions }

    func ensureRunning(_ spec: ContainerSpec) async throws -> (name: String, hostGateway: String) {
        starts += 1
        running.insert(spec.name)
        return (spec.name, "192.168.64.1")
    }

    func exec(
        name: String, workdir: String, env: [String: String], argv: [String],
        uid: Int?, gid: Int?, memoryLimitBytes: UInt64?
    ) async throws -> any ProcessHandle {
        executions += 1
        return FinishedTestHandle(exitCode: 0)
    }

    func runCapturing(
        name: String, argv: [String], env: [String: String], uid: Int, gid: Int
    ) async -> (exitCode: Int32, output: String)? { nil }

    func stop(name: String) async { running.remove(name) }
    func restart(name: String) async -> Bool { running.insert(name); return true }
    func remove(name: String) async -> Bool { running.remove(name); return true }
    func isRunning(_ name: String) async -> Bool { running.contains(name) }
    func containerExists(_ name: String) async -> Bool { running.contains(name) }
    func list() async -> [String] { Array(running) }
    func sampleResourceUsage(name: String) async -> ContainerResourceSample? {
        ContainerResourceSample(cpuPercent: 0, memoryUsedBytes: 0, memoryTotalBytes: 1, ioBytes: 0)
    }
    func currentDownloadProgress() async -> ContainerDownloadProgress? { nil }
    func probeControlPlane(name: String) async -> ContainerEngine.ControlPlaneProbe { .responsive }
    func probeDNS(name: String, hostname: String) async -> SandboxDNSProbe { .responsive }
    func resetNetwork() async {}
    func diagnoseKill(name: String) async -> ContainerKillDiagnosis {
        ContainerKillDiagnosis(containerRunning: running.contains(name), oomKills: nil, sample: nil)
    }
    func reconcileDisk(keepNames: Set<String>, keepPrefixes: Set<String>) async {}
    func removeDefaultRootfs() async {}
    func prefetchDefaultImage() async {}
    func checkDefaultImageUpdate() async -> ImageUpdateStatus { .idle }
    func reclaimMemoryNow() async {}
}

/// A process that has already exited with no output.
private final class FinishedTestHandle: ProcessHandle, @unchecked Sendable {
    let stdoutLines: AsyncThrowingStream<Data, Error>
    let stderrLines: AsyncThrowingStream<Data, Error>
    let processID: Int32 = 42
    private let exitCode: Int32

    init(exitCode: Int32) {
        let (stdout, stdoutContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let (stderr, stderrContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        stdoutContinuation.finish()
        stderrContinuation.finish()
        stdoutLines = stdout
        stderrLines = stderr
        self.exitCode = exitCode
    }

    func writeLine(_ data: Data) throws {}
    func closeStdin() {}
    func sendSignal(_ sig: Int32) {}
    func wait() async -> Int32 { exitCode }
    func forceCloseStreams() {}
}

/// Owns a published trust snapshot for the length of a test (`HostGitTrust.publish` holds its owner weakly).
private final class MonitorTrustOwner: Sendable {}

/// Runs `body` with `HostGitTrust.current` (what every task of the process reads) holding the snapshot that is current now,
/// merged with `projects`: no root that existed before is lost while it runs, and the only additions are the projects' own
/// roots, paths unique to the test. The snapshot is published under an owner that lives to the end of this function on
/// every exit path, a thrown error included; the union drops an owner that has been released, which restores the state
/// from before.
private func withPublishedTrust<T>(adding projects: [Project], _ body: () async throws -> T) async rethrows -> T {
    let owner = MonitorTrustOwner()
    HostGitTrust.publish(HostGitTrust.current.merging(projects: projects), by: owner)
    defer { withExtendedLifetime(owner) {} }
    return try await body()
}

/// `nucleic_monitor` with `container:`, as the agent calls it: through the tool server over HTTP, with the platform tools
/// of a run in `session`'s per-session layout registered on it (the same parent spec and recorded root `scratchCall`
/// passes). Returns the tool's text reply.
private func armMonitor(
    _ tools: NucleicPlatformTools, session: ScratchSession, container: String
) async throws -> String {
    let server = MCPApprovalServer()
    let port = try await server.start()
    defer { Task { await server.stop() } }
    let token = "monitor-token"
    await server.register(token: token) { _ in .deny(message: "n/a") }
    let run = RunSpec(
        sessionID: restartSession, worktree: session.worktree, prompt: AgentInput(text: "test"),
        container: parentSpec([rootMount(session.root), rootMount(session.worktreeBase)]),
        vmShareRoots: [session.root, session.worktreeBase], monitorEventSink: { _, _ in })
    await tools.register(
        on: server, token: token, run: NucleicPlatformToolRun(run), link: NucleicPlatformToolRunLink())
    await tools.registerMonitor(on: server, token: token, run: NucleicPlatformToolRun(run))

    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    let body: JSONValue = [
        "jsonrpc": "2.0", "id": 1, "method": "tools/call",
        "params": [
            "name": "nucleic_monitor",
            "arguments": ["command": "true", "description": "scratch watch", "container": .string(container)],
        ],
    ]
    request.httpBody = try body.encodedData()
    let (data, _) = try await URLSession.shared.data(for: request)
    let reply = try JSONValue(parsing: data)
    return reply["result"]?["content"]?[0]?["text"]?.stringValue
        ?? "<no text: \(String(decoding: data, as: UTF8.self))>"
}
#endif

// MARK: - H3 round 6e (E4): each selected mount keeps the parent's place inside the container

#if !os(Windows)
/// Round 6e (review C-1, C-12): a chat container places a project folder at its canonical spelling while the source is
/// the checked one, so the scratch container selected from it places each mount where the parent placed it, and its
/// working directory is spelled inside that place. Fails before this round: `select` placed every mount at its source
/// (`container: host`), so a path the agent names in its chat container did not exist in the scratch container.
@Suite("Scratch container mounts (round 6e): the parent's place for each mount")
struct ScratchContainerMountsPlaceTests {
    @Test func selectionKeepsTheParentsPlaceAndTheWorkdirFollowsIt() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-e4-place-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try FileManager.default.createDirectory(
            at: base.appendingPathComponent("project/wt", isDirectory: true), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let host = e4PlaceRealPath(base.appendingPathComponent("project").path)
        let parent = parentSpec([ContainerSpec.Mount(host: host, container: "/guest/project", readOnly: false)])
        let trust = HostGitTrustSnapshot.make(
            projects: [], controlBase: base.appendingPathComponent("control").path,
            sessionsRoot: base.appendingPathComponent("sessions").path)
        let selected = try ScratchContainerMounts.select(
            worktree: host + "/wt", parent: parent, recordedProjectRoot: host, trust: trust).get()
        #expect(selected == [ContainerSpec.Mount(host: host, container: "/guest/project", readOnly: false)])
        #expect(ScratchContainerMounts.guestPath(host + "/wt", inside: selected, trust: trust) == "/guest/project/wt")
        // A parent whose place equals its source (every older spec, and the tests above) is selected as before.
        let same = try ScratchContainerMounts.select(
            worktree: host + "/wt", parent: parentSpec([rootMount(host)]), recordedProjectRoot: host, trust: trust).get()
        #expect(same == [rootMount(host)])
        #expect(ScratchContainerMounts.guestPath(host + "/wt", inside: same, trust: trust) == host + "/wt")
    }
}

private func e4PlaceRealPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}
#endif
