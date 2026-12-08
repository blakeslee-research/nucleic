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

    // H3 fix 4 (.orchestra-notes/h3-g-fix-4.md): coverage is compared in the trust snapshot's spelling on both sides.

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

    // H3 fix 5 (.orchestra-notes/h3-g-fix-5.md): the worktree is checked at mount time in the bounded-walk spelling.

    // MARK: Every start is checked (part G2)

    // The `exec` operation starts a stopped scratch container again; it repeats the check of the first start (steps 1 to
    // 6), against the parent's spec and the recorded root, before every start. These drive `handleLinuxContainerCall`
    // itself over a real `ContainerManager` and an in-memory engine (no container runtime).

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

    // MARK: The monitor's start is checked too (part G3)

    // `nucleic_monitor` with a `container:` argument starts a stopped scratch container through `ensureRunning` with the
    // stored spec, so it repeats the check of `exec` first. The handler is private to the tool host, so these reach it as
    // the agent does: over the tool server's HTTP endpoint, with the monitor and the platform tools registered on it. The
    // server answers on tasks of its own, which do not inherit `HostGitTrust.override`, so the trust snapshot is published
    // under an owner for the length of the call (`withPublishedTrust`): the snapshot that is current, with the test's
    // project merged in, so no root the other tests read disappears while it is published, and the owner's release
    // restores the previous state on every exit path (every path added is unique to the test's folder).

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
}
#endif

/// The gate's git directory is the project's recorded one, never what the worktree's `.git` file names (section 3.8,
/// "Also in this part"). Goes through `AppStore` and a real worktree, so through `WorktreeManager.create` and `GitRunner`.
@MainActor
@Suite("Scratch container mounts: the gate's git directory, through AppStore", .serialized, .isolatedContainerSettings)
struct ScratchContainerMountsGateTests {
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
#endif

// MARK: - H3 round 6e (E4): each selected mount keeps the parent's place inside the container

#if !os(Windows)
/// Round 6e (review C-1, C-12): a chat container places a project folder at its canonical spelling while the source is
/// the checked one, so the scratch container selected from it places each mount where the parent placed it, and its
/// working directory is spelled inside that place. Fails before this round: `select` placed every mount at its source
/// (`container: host`), so a path the agent names in its chat container did not exist in the scratch container.
@Suite("Scratch container mounts (round 6e): the parent's place for each mount")
struct ScratchContainerMountsPlaceTests {
}

#endif
