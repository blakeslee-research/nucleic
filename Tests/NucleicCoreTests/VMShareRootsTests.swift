import Foundation
import Testing

@testable import NucleicCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if !os(Windows)
/// H3, part G fix 4 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, 3.8; .orchestra-notes/h3-g-fix-4.md): a session
/// VM shares what a scratch container would mount. `SessionController.vmSessionShares` selects the shares from the mounts
/// of the chat's own container (`ScratchContainerMounts.select`, the scratch rule itself), checks each and the worktree as
/// unmoved at the call, and takes the canonical worktree, inside a selected share, as the working directory.
/// `NucleicPlatformTools.vmShares` calls it on every VM tool call, right before the spec reaches `ensureRunning`.
/// Temporary directories only; nothing here starts a virtual machine or a container.
@Suite("Session VM shares: the scratch container's rule, checked where they are handed over")
struct VMShareRootsTests {
    // MARK: Honest layouts

    /// The per-session layout: the chat's container mounts the root, the worktree base and the session home. The VM
    /// gets the root alone (the base lies inside it), never the home, and starts in the canonical worktree.
    /// Protects: the shares are `select`'s result over `parent` (the old list was built from the recorded roots).
    @Test func perSessionLayoutSharesTheContainersRootMountOnly() throws {
        let fixture = try VMShareFixture()
        defer { fixture.cleanup() }
        let project = fixture.project(root: try fixture.directory("code/project"))
        let worktree = try fixture.worktree(of: project)
        let parent = try fixture.perSessionParent(of: project)

        let shares = fixture.shares(project, worktree: worktree, parent: parent)

        #expect(shares.refusal == nil)
        #expect(shares.mounts == [fixture.mount(GitWorktreeManager.canonical(project.rootPath))])
        #expect(!shares.mounts.contains { $0.host.hasPrefix(GitWorktreeManager.canonical(fixture.sessions)) })
        #expect(shares.workdir == GitWorktreeManager.canonical(worktree))
    }

    /// A custom worktree base outside the root: the root (it holds `.git`) and the base are both shared.
    @Test func customBaseOutsideTheRootSharesTheRootAndTheBase() throws {
        let fixture = try VMShareFixture()
        defer { fixture.cleanup() }
        let root = try fixture.directory("code/project")
        try fixture.directory("code/project/.git")
        let project = fixture.project(root: root, worktreeBase: fixture.path("trees"))
        let worktree = try fixture.worktree(of: project)
        let parent = try fixture.perSessionParent(of: project)

        let shares = fixture.shares(project, worktree: worktree, parent: parent)

        #expect(shares.refusal == nil)
        #expect(shares.mounts == [
            fixture.mount(GitWorktreeManager.canonical(root)),
            fixture.mount(GitWorktreeManager.canonical(project.resolvedWorktreeBase)),
        ])
        #expect(shares.workdir == GitWorktreeManager.canonical(worktree))
    }

    /// The working directory is the worktree spelled inside the selected share that holds it (round 6d:
    /// `ScratchContainerMounts.path(walkedWorktree, spelledInside:trust:)`; with a parent mounting the canonical root it is
    /// the canonical worktree) and lies inside a selected share, compared as `select` compares.
    /// Protects: the working directory taken from a covering share, never a path no share holds.
    @Test func workingDirectoryLiesInsideTheSelectedShare() throws {
        let fixture = try VMShareFixture()
        defer { fixture.cleanup() }
        let project = fixture.project(root: try fixture.directory("code/project"))
        let worktree = try fixture.worktree(of: project)
        let trust = fixture.snapshot([project])

        let shares = SessionController.vmSessionShares(
            for: project, worktree: worktree, parent: try fixture.perSessionParent(of: project), trust: trust)

        #expect(shares.workdir == GitWorktreeManager.canonical(worktree))
        #expect(shares.workdir != project.rootPath)
        #expect(shares.mounts.contains { ScratchContainerMounts.covers($0.host, shares.workdir, trust: trust) })
    }

    /// The user's own link above the project (another volume linked into the home folder): the project and worktree are
    /// recorded through the link, the container mounts the root as `GitWorktreeManager.canonical` made it. Shared, in the
    /// parent's own spelling, starting in the canonical worktree.
    /// Protects: `select`'s coverage in the bounded-walk spelling (lexically the worktree is not inside the mount:
    /// `.worktreeNotCovered`), and `verifyAtMountTime(selected, worktree: walkedWorktree)` (the lexical worktree spelled
    /// through the link would read as moved).
    @Test func projectBehindTheUsersLinkAboveItsRootIsShared() throws {
        let fixture = try VMShareFixture()
        defer { fixture.cleanup() }
        let real = try fixture.directory("volume/project")
        try fixture.link("home", to: fixture.path("volume"))
        let project = fixture.project(root: fixture.path("home/project"))
        try fixture.directory("volume/project/.nucleic/worktrees/s1")
        let worktree = project.resolvedWorktreeBase + "/s1"
        let parent = try fixture.perSessionParent(of: project)

        let shares = fixture.shares(project, worktree: worktree, parent: parent)

        #expect(shares.refusal == nil)
        #expect(shares.mounts == [fixture.mount(GitWorktreeManager.canonical(real))])
        #expect(!shares.mounts.contains { $0.host.hasPrefix(fixture.path("home")) })
        #expect(shares.workdir == GitWorktreeManager.canonical(worktree))
        #expect(shares.workdir != worktree)
    }

    // MARK: M1: a folder the agent linked in, or one it can rename

    /// A Control-style project (its root inside the control base, which the shared container mounts read-write) whose
    /// root was replaced by a link to a folder outside BEFORE the turn: `vmShareRoots(for:)` already holds the link's
    /// target, so the old check compared the target with itself and shared it. Now refused, nothing shared.
    /// Fails against the old code (it returned the target as the share). Protected by `select` over the parent's mounts
    /// (the walk refuses the link below the control base, so nothing covers the worktree).
    @Test func controlProjectRootLinkedBeforeTheTurnIsRefused() throws {
        let fixture = try VMShareFixture()
        defer { fixture.cleanup() }
        let target = try fixture.directory("outside/project")
        try fixture.directory("outside/project/.git")
        try fixture.directory("outside/project/.nucleic/worktrees/s1")
        try fixture.link(fixture.control + "/project", to: target)
        let project = fixture.project(root: fixture.control + "/project")
        let worktree = project.resolvedWorktreeBase + "/s1"
        #expect(SessionController.vmShareRoots(for: project).first == GitWorktreeManager.canonical(target))

        let shares = fixture.shares(project, worktree: worktree, parent: fixture.controlParent())

        #expect(shares.refusal != nil)
        #expect(shares.mounts.isEmpty)
        #expect(shares.workdir.isEmpty)
    }

    /// A project nested in another agent-writable root, whose chat's container mounts the enclosing root (the shared
    /// Control layout): the VM gets that enclosing mount, the one the container already has, never the nested folder
    /// alone, which an agent could rename through the enclosing one.
    /// Fails against the old code (it shared the project folder). Protects: the shares are `select`'s result over the
    /// parent's mounts.
    @Test func nestedProjectSharesTheEnclosingMountOnly() throws {
        let fixture = try VMShareFixture()
        defer { fixture.cleanup() }
        let root = try fixture.directory("control/project")
        try fixture.directory("control/project/.git")
        let project = fixture.project(root: root)
        let worktree = try fixture.worktree(of: project)
        let trust = fixture.snapshot([project])
        // `root` is in the `realpath` spelling, as the snapshot holds its roots.
        #expect(trust.isNestedInAnotherRoot(root))

        let shares = SessionController.vmSessionShares(
            for: project, worktree: worktree, parent: fixture.controlParent(), trust: trust)

        #expect(shares.refusal == nil)
        #expect(shares.mounts == [fixture.mount(GitWorktreeManager.canonical(fixture.control))])
        #expect(!shares.mounts.contains { $0.host == GitWorktreeManager.canonical(root) })
        #expect(shares.workdir == GitWorktreeManager.canonical(worktree))
    }

    /// A project nested in another sandboxed project's root, whose chat's container mounts the nested root itself (no
    /// enclosing mount): refused as nested, nothing shared.
    /// Fails against the old code (it shared the nested root). Protects: step 4 of `select` (`.nestedRoot`).
    @Test func nestedProjectWithoutAnEnclosingMountIsRefused() throws {
        let fixture = try VMShareFixture()
        defer { fixture.cleanup() }
        let outer = fixture.project(root: try fixture.directory("outer"))
        let inner = fixture.project(root: try fixture.directory("outer/inner"))
        let worktree = try fixture.worktree(of: inner)

        let shares = SessionController.vmSessionShares(
            for: inner, worktree: worktree, parent: try fixture.perSessionParent(of: inner),
            trust: fixture.snapshot([outer, inner]))

        #expect(shares.refusal == .nestedRoot)
        #expect(shares.mounts.isEmpty)
        #expect(shares.workdir.isEmpty)
    }

    /// The worktree replaced by a link to a folder outside: the walk refuses the link below the root. Refused.
    @Test func worktreeReplacedByALinkBelowTheRootIsRefused() throws {
        let fixture = try VMShareFixture()
        defer { fixture.cleanup() }
        let project = fixture.project(root: try fixture.directory("code/project"))
        try fixture.directory("code/project/.nucleic/worktrees")
        let outside = try fixture.directory("victim")
        let worktree = project.resolvedWorktreeBase + "/s1"
        try fixture.link(worktree, to: outside)

        let shares = fixture.shares(project, worktree: worktree, parent: try fixture.perSessionParent(of: project))

        #expect(shares.refusal == .worktreeNotCovered)
        #expect(shares.mounts.isEmpty)
        #expect(!shares.workdir.hasPrefix(outside))
    }

    // MARK: The check at the call

    /// The root is replaced by a link after the turn started (the parent's spec and the snapshot were made before): the
    /// selection still succeeds (it follows a link at a root whose parent is no root), so only the check at the call can
    /// see it: exactly `.rootMoved`.
    /// Protects: `ScratchContainerMounts.verifyAtMountTime(selected, ...)` in `vmSessionShares` (without it the link and
    /// its target are shared).
    @Test func rootReplacedAfterTheTurnStartedIsRefusedAtTheCall() throws {
        let fixture = try VMShareFixture()
        defer { fixture.cleanup() }
        let root = try fixture.directory("plain-project")
        let project = fixture.project(root: root)
        let trust = fixture.snapshot([project])
        let parent = try fixture.perSessionParent(of: project)
        let recorded = SessionController.vmShareRoots(for: project).first
        try fixture.replaceByLink(root)

        let shares = SessionController.vmSessionShares(
            worktree: root, parent: parent, recordedProjectRoot: recorded, trust: trust)

        #expect(shares.refusal == .rootMoved)
        #expect(shares.mounts.isEmpty)
        #expect(shares.workdir.isEmpty)
    }

    /// A custom base outside the root, the root replaced by a link: the base still covers the worktree, but the replaced
    /// root is refused, not silently dropped (review 3, N2).
    /// Fails against the old code (it dropped the root and shared the base). Protects: `verifyAtMountTime` over every
    /// selected share.
    @Test func aReplacedRootRefusesEvenWhenTheBaseCoversTheWorktree() throws {
        let fixture = try VMShareFixture()
        defer { fixture.cleanup() }
        let root = try fixture.directory("code/project")
        try fixture.directory("code/project/.git")
        let project = fixture.project(root: root, worktreeBase: fixture.path("trees"))
        let worktree = try fixture.worktree(of: project)
        let trust = fixture.snapshot([project])
        let parent = try fixture.perSessionParent(of: project)
        let recorded = SessionController.vmShareRoots(for: project).first
        try fixture.replaceByLink(root)

        let shares = SessionController.vmSessionShares(
            worktree: worktree, parent: parent, recordedProjectRoot: recorded, trust: trust)

        #expect(shares.refusal == .rootMoved)
        #expect(shares.mounts.isEmpty)
    }

    // MARK: Nothing to select from

    /// No project: no share and a refusal (finding S2; the old code shared the worktree alone, unchecked).
    /// Protects: `guard let recordedProjectRoot, ...` in `vmSessionShares`.
    @Test func noProjectIsRefused() throws {
        let fixture = try VMShareFixture()
        defer { fixture.cleanup() }
        let worktree = try fixture.directory("w")
        let parent = fixture.parentSpec([fixture.mount(fixture.base)])

        let shares = SessionController.vmSessionShares(
            for: nil, worktree: worktree, parent: parent, trust: fixture.snapshot([]))

        #expect(shares.refusal == .worktreeNotCovered)
        #expect(shares.mounts.isEmpty)
        #expect(shares.workdir.isEmpty)
    }

    /// A run with no container of its own on this Mac (a run leased from a peer, a host fallback): nothing to select
    /// from, refused.
    @Test func noContainerOfItsOwnIsRefused() throws {
        let fixture = try VMShareFixture()
        defer { fixture.cleanup() }
        let project = fixture.project(root: try fixture.directory("code/project"))
        let worktree = try fixture.worktree(of: project)

        let shares = fixture.shares(project, worktree: worktree, parent: nil)

        #expect(shares.refusal == .noParentContainer)
        #expect(shares.mounts.isEmpty)
    }

    /// `vmShareRoots(for:)` is unchanged: the pair `[root, base]`, the first being the recorded project root.
    @Test func recordedRootsAreStillTheCanonicalPair() throws {
        let fixture = try VMShareFixture()
        defer { fixture.cleanup() }
        let project = fixture.project(root: try fixture.directory("code/project"))
        let roots = SessionController.vmShareRoots(for: project)
        // The worktree base does not exist yet: it is spelled as `canonical` spells it once it exists (h3-part-J-2,
        // item 3, `canonicalAllowingMissing`), so the expectation is taken after the folder is made.
        try FileManager.default.createDirectory(atPath: project.resolvedWorktreeBase, withIntermediateDirectories: true)
        #expect(
            roots == [GitWorktreeManager.canonical(project.rootPath), GitWorktreeManager.canonical(project.resolvedWorktreeBase)])
    }

    /// The agent's message names no path and no hash.
    @Test func refusalMessageNamesNoPath() {
        let message = NucleicPlatformTools.vmShareRefusalMessage()
        #expect(message.hasPrefix("The virtual machine was not started: "))
        #expect(!message.contains("/"))
        #expect(!message.contains("~"))
        #expect(message.range(of: #"[0-9a-f]{7,}"#, options: .regularExpression) == nil)
    }
}

/// A temporary directory resolved with `realpath`, with a control base and a sessions root of its own; never the data
/// root or the home folder.
private final class VMShareFixture {
    let base: String
    let control: String
    let sessions: String

    init() throws {
        let made = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-vm-shares-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        if let pointer = realpath(made, nil) {
            base = String(cString: pointer)
            free(pointer)
        } else {
            base = made
        }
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

    /// Creates `<base>/<relative>` (or the absolute path) and returns it.
    @discardableResult
    func directory(_ relative: String) throws -> String {
        let path = relative.hasPrefix("/") ? relative : path(relative)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    /// A link at `linkPath` (relative to the base, or absolute) pointing at `destination`; its parent is created.
    func link(_ linkPath: String, to destination: String) throws {
        let absolute = linkPath.hasPrefix("/") ? linkPath : path(linkPath)
        try FileManager.default.createDirectory(
            atPath: (absolute as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: absolute, withDestinationPath: destination)
    }

    /// Moves `path` to `<path>-moved` and leaves a link at `path` pointing there: the swap an agent could make.
    func replaceByLink(_ path: String) throws {
        let moved = path + "-moved"
        try FileManager.default.moveItem(atPath: path, toPath: moved)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: moved)
    }

    func project(root: String, worktreeBase: String? = nil) -> Project {
        Project(
            name: "vm-shares", rootPath: root, defaultBranch: "main", worktreeBase: worktreeBase,
            sandbox: ProjectSandbox(enabled: true))
    }

    /// `<worktree base>/s1`, created.
    func worktree(of project: Project) throws -> String {
        try directory(project.resolvedWorktreeBase + "/s1")
    }

    func snapshot(_ projects: [Project]) -> HostGitTrustSnapshot {
        HostGitTrustSnapshot.make(projects: projects, controlBase: control, sessionsRoot: sessions)
    }

    func mount(_ host: String, readOnly: Bool = false) -> ContainerSpec.Mount {
        ContainerSpec.Mount(host: host, container: host, readOnly: readOnly)
    }

    func parentSpec(_ mounts: [ContainerSpec.Mount]) -> ContainerSpec {
        ContainerSpec(
            name: "nucleic-vm-shares-parent", image: "test-image", mounts: mounts, workdir: "/", env: [:],
            idleTimeout: 60, agentHomeStaging: "", agentHomeWritable: "")
    }

    /// A per-session container's mounts: the canonical root and worktree base, and the session home. (Round 6d: the product
    /// now mounts the checked paths, `SessionController.checkedProjectMounts`, which `realpath` spells; this canonical
    /// spelling stays a valid parent for these selection tests, and `AppStoreRoundSixDTests` covers the checked one.)
    func perSessionParent(of project: Project) throws -> ContainerSpec {
        let home = try directory("sessions/S1/claude-home")
        return parentSpec([
            mount(GitWorktreeManager.canonical(project.rootPath)),
            mount(GitWorktreeManager.canonical(project.resolvedWorktreeBase)), mount(home),
        ])
    }

    /// As `SessionController.containerSpec` mounts the shared Control container: the control base and the sessions root.
    func controlParent() -> ContainerSpec {
        parentSpec([mount(GitWorktreeManager.canonical(control)), mount(GitWorktreeManager.canonical(sessions))])
    }

    /// The shares for `project`'s chat under a snapshot of `project` alone.
    func shares(
        _ project: Project, worktree: String, parent: ContainerSpec?
    ) -> (mounts: [ContainerSpec.Mount], workdir: String, refusal: ScratchContainerMounts.Refusal?) {
        SessionController.vmSessionShares(
            for: project, worktree: worktree, parent: parent, trust: snapshot([project]))
    }
}

/// SOURCE PINS on `NucleicPlatformTools.swift` and the Sources tree: the VM tool handlers need a running `MacVMManager`
/// (a virtual machine), so they are not driven. Each pin names the product lines it protects.
@Suite("VM tools: shares from the checked value of their own run; lifecycle never reopens unchecked (source pins)")
struct VMControlSharesTests {
    private static var repositoryRoot: URL {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        return root
    }

    private static func text(_ relative: String) throws -> String {
        try String(contentsOf: repositoryRoot.appendingPathComponent(relative), encoding: .utf8)
    }

    private static func platformToolsLines() throws -> [String] {
        try text("Sources/NucleicCore/Runtime/NucleicPlatformTools.swift").components(separatedBy: "\n")
    }

    /// The trimmed code lines of `text`: not blank, not a `//` comment.
    private static func codeLines(_ text: String) -> [String] {
        text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("//") }
    }

    /// The code lines (no comment lines) of the member that starts with `prefix`, up to its closing brace.
    private static func body(of prefix: String, in lines: [String]) -> [String]? {
        guard let start = lines.firstIndex(where: { $0.hasPrefix(prefix) }),
            let end = lines[(start + 1)...].firstIndex(where: { $0 == "    }" })
        else { return nil }
        return lines[start..<end].filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
    }

    /// The lines of one `case` of the operation switch, from its label to the next label.
    private static func section(_ label: String, in code: [String]) -> [String]? {
        guard let start = code.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix(label) })
        else { return nil }
        let rest = code[(start + 1)...]
        let end =
            rest.firstIndex {
                let trimmed = $0.trimmingCharacters(in: .whitespaces)
                return trimmed.hasPrefix("case \"") || trimmed.hasPrefix("default:")
            } ?? code.endIndex
        return Array(code[start..<end])
    }

    /// The lines of the call that opens on `code[start]`, up to the line where its parentheses balance.
    private static func call(startingAt start: Int, in code: [String]) -> [String] {
        var depth = 0
        var result: [String] = []
        for line in code[start...] {
            result.append(line)
            depth += line.filter { $0 == "(" }.count - line.filter { $0 == ")" }.count
            if depth <= 0 { break }
        }
        return result
    }

    private static let builders = [
        "handleMacVMExecCall", "handleMacVMComputerCall", "handleMacVMComputerBatchCall",
        "handleMacVMClearNotificationsCall", "handleMacVMOperatorCall", "handleLinuxVMExecCall",
        "handleLinuxVMComputerCall", "handleLinuxVMComputerBatchCall",
    ]

    /// S6. Every construction of a VM spec under `Sources/` is known: the eight builders, the leased-guest lane
    /// (`MacVMWorkspaceExecProvider`, a peer's spec; a stated limit) and the dev spike. In each builder the shares are
    /// decided once by `vmShares`, a refusal returns `.denied` before the spec, and the spec's `mounts:` and `workdir:`
    /// arguments are that checked value (directly, or through `let mounts = shares.mounts` /
    /// `let guestWorkdir = shares.workdir`). A ninth builder, or a builder handing the spec any other list or folder,
    /// fails here.
    @Test func everyVMSpecIsBuiltFromTheCheckedShares() throws {
        var found: [String: Int] = [:]
        let sources = Self.repositoryRoot.appendingPathComponent("Sources")
        let walker = try #require(FileManager.default.enumerator(atPath: sources.path))
        for case let relative as String in walker where relative.hasSuffix(".swift") {
            let file = "Sources/" + relative
            for line in Self.codeLines(try Self.text(file))
            where line.contains("MacVMSpec(") || line.contains("MacVMSpec.init(") {
                found[file, default: 0] += 1
            }
        }
        #expect(found == [
            "Sources/NucleicCore/Runtime/NucleicPlatformTools.swift": 8,
            "Sources/NucleicCore/MacVM/MacVMWorkspaceExecProvider.swift": 1,
            "Sources/macvm-spike/main.swift": 2,
        ], "VM specs are constructed in: \(found)")

        let lines = try Self.platformToolsLines()
        var inBuilders = 0
        for name in Self.builders {
            guard let code = Self.body(of: "    private func \(name)(", in: lines) else {
                Issue.record("\(name) not found")
                continue
            }
            let decide = code.indices.filter { code[$0].contains("let shares = vmShares(shareInputs, sessionID: sid)") }
            let refuse = code.firstIndex {
                $0.contains("if let message = shares.refusal { return .denied(message: message) }")
            }
            let specs = code.indices.filter { code[$0].contains("MacVMSpec(") }
            inBuilders += specs.count
            #expect(decide.count == 1 && refuse != nil && specs.count == 1, "\(name) lacks a step")
            guard decide.count == 1, let refuse, let spec = specs.first else { continue }
            #expect(decide[0] < refuse && refuse < spec, "\(name): wrong order")
            #expect(code.filter { $0.contains("shares =") }.count == 1, "\(name) binds `shares` twice")
            let arguments = Self.call(startingAt: spec, in: code)
            let mountsDirect = arguments.contains { $0.contains("mounts: shares.mounts,") }
            let mountsBound = arguments.contains { $0.contains("mounts: mounts,") }
                && code.filter { $0.contains("let mounts = shares.mounts") }.count == 1
                && !code.contains { $0.contains("var mounts") }
            #expect(mountsDirect || mountsBound, "\(name): the spec's mounts are not the checked shares")
            let workdirDirect = arguments.contains { $0.contains("workdir: shares.workdir,") }
            let workdirBound = arguments.contains { $0.contains("workdir: guestWorkdir,") }
                && code.filter { $0.contains("let guestWorkdir = shares.workdir") }.count == 1
                && !code.contains { $0.contains("var guestWorkdir") }
            #expect(workdirDirect || workdirBound, "\(name): the spec's working directory is not the checked one")
            #expect(arguments.filter { $0.contains("mounts:") }.count == 1)
            #expect(arguments.filter { $0.contains("workdir:") }.count == 1)
        }
        #expect(inBuilders == 8, "a VM spec is built outside the eight builders")
    }

    /// S2. No VM tool reads a value another run's registration may have replaced: the actor-wide `vmShareRoots` is gone,
    /// `register` captures one `VMShareInputs(run)` (the run's worktree, its own container spec, its recorded root) and
    /// hands it to each of the ten VM handlers through that handler's own closure, and `vmShares` selects from it
    /// against the current trust snapshot. The monitor's scratch check reads the recorded root its own registration
    /// captured.
    @Test func vmToolsReadTheValueCapturedForTheirOwnRun() throws {
        let lines = try Self.platformToolsLines()
        let code = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.hasPrefix("//") }
        #expect(!code.contains { $0.contains("private var vmShareRoots") })
        for line in code where line.contains("vmShareRoots") {
            let allowed = line.contains("run.vmShareRoots") || line.contains("self.vmShareRoots = ")
                || line.contains("var vmShareRoots: [String]")
            #expect(allowed, "an actor-wide read of the share roots: \(line)")
        }
        let register = try #require(Self.body(of: "    func register(", in: lines))
        #expect(register.filter { $0.contains("let vmShareInputs = VMShareInputs(run)") }.count == 1)
        for name in Self.builders + ["handleMacVMControlCall", "handleLinuxVMControlCall"] {
            let passed = name == "handleMacVMClearNotificationsCall"
                ? "return await self.\(name)(shareInputs: vmShareInputs)"
                : "return await self.\(name)(call, shareInputs: vmShareInputs)"
            #expect(register.filter { $0.contains(passed) }.count == 1, "\(name) is not handed its run's inputs")
            let handler = try #require(Self.body(of: "    private func \(name)(", in: lines))
            #expect(handler.contains { $0.contains("shareInputs: VMShareInputs") }, "\(name) takes no inputs")
        }
        let inputs = try #require(Self.body(of: "    struct VMShareInputs", in: lines))
        #expect(inputs.contains { $0.contains("parent = run.container") })
        #expect(inputs.contains { $0.contains("recordedProjectRoot = run.vmShareRoots.first") })
        let shares = try #require(Self.body(of: "    private func vmShares(", in: lines))
        let joined = shares.joined(separator: "\n")
        #expect(joined.contains("SessionController.vmSessionShares("))
        #expect(joined.contains("parent: inputs.parent, recordedProjectRoot: inputs.recordedProjectRoot"))
        #expect(joined.contains("trust: HostGitTrust.current"))
        #expect(joined.contains("readOnly: parentMount.readOnly"))
        let monitor = try #require(Self.body(of: "    func registerMonitor(", in: lines))
        #expect(monitor.contains { $0.contains("let recordedProjectRoot = run.vmShareRoots.first") })
        #expect(monitor.contains { $0.contains("self.handleMonitorCall(call, recordedProjectRoot: recordedProjectRoot)") })
    }

    /// S1. `resume` never calls the manager's resume (no `manager.resume(` anywhere in the file): for a machine paused in
    /// memory or saved to disk it runs the check of a start, returns its refusal as `.denied`, and on a pass replies that
    /// the machine stays suspended; it starts and stops nothing.
    @Test func resumeIsCheckedAndNeverResumes() throws {
        let lines = try Self.platformToolsLines()
        let code = try #require(Self.body(of: "    private func performVMControl(", in: lines))
        let resume = try #require(Self.section("case \"resume\":", in: code))
        let paused = resume.firstIndex { $0.contains("guard await manager.isPaused(name: vmName) else {") }
        let check = resume.firstIndex {
            $0.contains("if let message = vmControlShareRefusal(shareInputs, sessionID: sid) {")
        }
        let deny = resume.firstIndex { $0.contains("return .denied(message: message)") }
        let suspended = resume.firstIndex { $0.contains("state: \"suspended\",") }
        #expect(paused != nil && check != nil && deny != nil && suspended != nil, "a step is missing")
        if let paused, let check, let deny, let suspended {
            #expect(paused < check && check < deny && deny < suspended, "resume: wrong order")
        }
        #expect(!resume.contains { $0.contains(".resume(") || $0.contains("ensureRunning(") })
        #expect(!resume.contains { $0.contains("manager.stop(") || $0.contains("vmControlStoppedInstead(") })
        let fileCode = lines.filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        #expect(!fileCode.contains { $0.contains("manager.resume(") }, "the manager's resume is reachable")
    }

    /// `restart` is checked and then never reaches the engine's restart: the machine is stopped (S5: after a bounded
    /// `sync` in a Linux guest that is live and not paused) and the next command boots it with a freshly checked list.
    @Test func restartIsCheckedSyncsLinuxAndOnlyStops() throws {
        let lines = try Self.platformToolsLines()
        let code = try #require(Self.body(of: "    private func performVMControl(", in: lines))
        let restart = try #require(Self.section("case \"restart\":", in: code))
        let check = restart.firstIndex {
            $0.contains("if let message = vmControlShareRefusal(shareInputs, sessionID: sid) {")
        }
        let deny = restart.firstIndex { $0.contains("return .denied(message: message)") }
        let stop = restart.firstIndex { $0.contains("return await vmControlStoppedInstead(") }
        #expect(check != nil && deny != nil && stop != nil, "a step is missing")
        if let check, let deny, let stop { #expect(check < deny && deny < stop, "restart: wrong order") }
        #expect(restart.contains { $0.contains("syncFirst: label == \"Linux\")") })
        #expect(!lines.filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.contains {
            $0.contains("manager.restart(")
        })

        let stopped = try #require(Self.body(of: "    private func vmControlStoppedInstead(", in: lines))
        let gate = stopped.firstIndex {
            $0.contains("if syncFirst, await manager.isRunning(name: vmName), await !manager.isPaused(name: vmName) {")
        }
        let sync = stopped.firstIndex { $0.contains("_ = try? await manager.run(") }
        let power = stopped.firstIndex { $0.contains("await manager.stop(name: vmName)") }
        #expect(gate != nil && sync != nil && power != nil)
        if let gate, let sync, let power { #expect(gate < sync && sync < power) }
        let joined = stopped.joined(separator: "\n")
        #expect(joined.contains("command: \"/bin/sync\""))
        #expect(joined.contains("timeoutNanos: Self.restartSyncTimeoutNanos"))
        #expect(!stopped.contains { $0.contains(".resume(") || $0.contains(".restart(") || $0.contains("ensureRunning(") })
        #expect(NucleicPlatformTools.restartSyncTimeoutNanos > 0)
        #expect(NucleicPlatformTools.restartSyncTimeoutNanos <= 60_000_000_000)
    }

    /// The lifecycle check is the start check (`vmShares` on the handler's own inputs), and exactly `resume` and `restart`
    /// carry it; `status`, `stop`, `suspend` and `kill` open no share and carry none.
    @Test func theCheckIsTheStartCheck() throws {
        let lines = try Self.platformToolsLines()
        let refusal = try #require(Self.body(of: "    private func vmControlShareRefusal(", in: lines))
        #expect(refusal.contains { $0.contains("vmShares(inputs, sessionID: sid).refusal") })
        let code = try #require(Self.body(of: "    private func performVMControl(", in: lines))
        #expect(code.filter { $0.contains("vmControlShareRefusal(") }.count == 2, "exactly resume and restart are checked")
        for label in ["case \"status\":", "case \"stop\":", "case \"suspend\":", "case \"kill\", \"remove\":"] {
            let part = try #require(Self.section(label, in: code))
            #expect(!part.contains { $0.contains("vmControlShareRefusal(") || $0.contains("vmControlStoppedInstead(") })
        }
        for name in ["handleMacVMControlCall", "handleLinuxVMControlCall"] {
            let handler = try #require(Self.body(of: "    private func \(name)(", in: lines))
            #expect(handler.contains { $0.contains("shareInputs: shareInputs, sessionID: sid)") }, "\(name) drops its inputs")
        }
    }

    /// S7. The lifecycle tools' description promises what `resume` and `restart` do now.
    @Test func theDescriptionSaysWhatResumeAndRestartDo() throws {
        let text = try Self.text("Sources/NucleicCore/Claude/MCPApprovalServer.swift")
        #expect(!text.contains("`resume` restores it exactly where it left off"))
        #expect(!text.contains("stops and reboots it in place"))
        #expect(text.contains("(`resume` only confirms that;"))
        #expect(text.contains("`restart` stops it, and the next "))
    }
}
#endif
