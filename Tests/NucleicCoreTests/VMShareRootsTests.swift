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

    // MARK: Nothing to select from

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

}
#endif
