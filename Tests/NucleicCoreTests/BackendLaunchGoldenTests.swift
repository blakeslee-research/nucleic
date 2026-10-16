import Foundation
import HydrangeaWorkspaceRuntime
import Testing

@testable import NucleicCore

/// A2 P6 launch golden: the five backends launch their containerized runs through the host's
/// workspace port, and a running session must see no change. For each backend this drives a real run
/// against an in-memory container engine, with the host's workspace port recorded on the way through,
/// and pins three things:
///
/// - **The engine exec is the app-shaped exec.** What the engine receives equals, field for field,
///   what the pre-P6 call `ContainerManager.exec(name:workdir:env:argv:uid:gid:)` produced from the
///   env and argv the backend assembled (``NucleicExecConventions/workspaceExec``): argv, env (the
///   spawn-attempt key stripped), workdir, user, stdin and memory cap. The backends' env and argv
///   assembly is unchanged code; this pins the seam.
/// - **Attribution (the deliberate delta, owner decision 2026-10-16).** Every container exec is
///   attributed to the run's session (the lease owner), so it is bound to its kernel-gate subject
///   with or without the interceptor; before, only an exec whose env carried the session key was.
///   Claude's exec also carries its spawn attempt and the observer it handed the port
///   (`launch(_:in:as:observing:)`); no backend puts the spawn-attempt key in its env any more.
/// - **The spec env and argv per backend** (structure that a transcription can state exactly: the
///   executable, the subcommand tail, the spec's and the run's env, the interceptor env exactly when
///   the backend merged it before, the bearer token where the lease names one).
/// - **The lifecycle.** One prepare with the run's lease, whose relayed control socket is noted for
///   host shells (now for all five backends, the one deliberate P6 change), one launch, one release,
///   and no lease left held. A host placement never reaches the workspace port, and its process is
///   launched on the backend's own process host with the same argv and env shape.
///
/// Darwin-only, like every suite that drives a container manager.
#if !os(Linux)
@Suite("Backend launch golden (A2 P6)", .serialized)
struct BackendLaunchGoldenTests {
    enum Backend: String, CaseIterable, Sendable {
        case claude, codexAppServer, codexExec, grokBuild, acp
    }

    static let acpAgent = ACPAgent(
        backend: .opencode, displayName: "Golden ACP", executable: "golden-acp",
        launchArgs: ["acp", "--golden"], sku: "golden-acp", containerHomeDirs: [], authEnvVars: [],
        credentialFile: nil, supportsContainerizedRuns: true)

    /// The interceptor's env, by the names a backend merged under its spec env before P6.
    static let interceptorKeys = [
        "NUCLEIC_GIT_HOOK_URL", "NUCLEIC_GIT_HOOK_TOKEN", "NUCLEIC_GH_HOOK_URL",
        NucleicExecConventions.sessionIDKey, "NUCLEIC_SHELL_HOOK_URL",
    ]

    struct Fixture {
        let engine: RecordingContainerEngine
        let manager: ContainerManager
        let host: RecordingRuntimeHost
        let coordinator: ConflictCoordinator?
        let worktree: String
        let socket: String
    }

    static func fixture(coordinator: ConflictCoordinator? = ConflictCoordinator()) throws -> Fixture {
        let engine = RecordingContainerEngine()
        let manager = NucleicWorkspaceHost().containerManager(engine: engine)
        let host = RecordingRuntimeHost(
            base: NucleicRuntimeHost(
                containerManager: manager,
                credentials: NucleicCredentialPort(sources: .init(claude: nil, codexPlan: { nil })),
                conflictCoordinator: coordinator))
        let worktree = FileManager.default.temporaryDirectory
            .appendingPathComponent("a2p6-golden-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
        // A unix socket path must stay under the 104-byte sun_path limit.
        let socket = "/tmp/a2p6-\(UUID().uuidString.prefix(8)).sock"
        return Fixture(
            engine: engine, manager: manager, host: host, coordinator: coordinator,
            worktree: worktree, socket: socket)
    }

    static func make(
        _ backend: Backend, _ fixture: Fixture, executable: String? = nil,
        containerized: Bool = true
    ) -> any AgentBackend {
        let manager = fixture.manager
        let host = fixture.host
        let coordinator = fixture.coordinator
        switch backend {
        case .claude:
            var configuration = ClaudeCodeBackend.Configuration()
            if let executable { configuration.executable = executable }
            return ClaudeCodeBackend(
                configuration: configuration, containerManager: manager,
                conflictCoordinator: coordinator, host: host)
        case .codexAppServer:
            var configuration = CodexAppServerBackend.Configuration()
            if let executable { configuration.executable = executable }
            return CodexAppServerBackend(
                configuration: configuration, containerManager: manager,
                conflictCoordinator: coordinator, host: host)
        case .codexExec:
            var configuration = CodexExecBackend.Configuration()
            if let executable { configuration.executable = executable }
            return CodexExecBackend(
                configuration: configuration, containerManager: manager,
                conflictCoordinator: coordinator, host: host)
        case .grokBuild:
            var configuration = GrokBuildBackend.Configuration()
            if let executable { configuration.executable = executable }
            return GrokBuildBackend(
                configuration: configuration, conflictCoordinator: coordinator,
                containerManager: manager, host: host)
        case .acp:
            return ACPBackend(
                configuration: .init(agent: acpAgent, executable: executable ?? acpAgent.executable),
                conflictCoordinator: coordinator, containerManager: manager, host: host)
        }
    }

    static func container(_ fixture: Fixture, label: String, interceptor: Bool) -> ContainerSpec {
        ContainerSpec(
            name: "nucleic-golden-\(label)", image: "golden-image", mounts: [],
            workdir: fixture.worktree, env: ["SPEC_ENV": "spec", "SHARED_ENV": "spec"],
            idleTimeout: 60, agentHomeStaging: "/staging", agentHomeWritable: "/home/agent",
            runAsUID: 501, runAsGID: 20, role: .sessionContainer,
            relayedSockets: [.control(hostPath: fixture.socket)],
            extensions: .nucleic(installGitInterceptor: interceptor))
    }

    static func run(
        _ backend: Backend, container: ContainerSpec?, worktree: String,
        extraEnv: [String: String] = [:]
    ) -> RunSpec {
        RunSpec(
            sessionID: SessionID(rawValue: "a2p6-golden-\(backend.rawValue)"), worktree: worktree,
            prompt: AgentInput(text: "golden"), container: container,
            extraEnv: ["RUN_ENV": "run", "SHARED_ENV": "run"].merging(extraEnv) { _, new in new })
    }

    /// Run to the end (the engine's process exits at once), bounded so a hang fails rather than
    /// stalls the suite.
    static func drive(_ backend: any AgentBackend, _ run: RunSpec) async {
        let drained = Task {
            do { for try await _ in backend.start(run) {} } catch {}
        }
        let deadline = Task {
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            drained.cancel()
        }
        await drained.value
        deadline.cancel()
        await backend.shutdown()
    }

    /// The pre-P6 app-shaped exec for what the backend handed the port.
    static func appShapedExec(_ launch: RecordingWorkspaces.Launch, container: ContainerSpec)
        -> WorkspaceExec
    {
        NucleicExecConventions.workspaceExec(
            workdir: container.workdir, env: launch.spec.env,
            argv: [launch.spec.executable] + launch.spec.args, uid: container.runAsUID,
            gid: container.runAsGID, memoryLimitBytes: nil)
    }

    // MARK: Container placement

    struct ContainerCase: Sendable, CustomStringConvertible {
        let backend: Backend
        let interceptor: Bool
        let coordinator: Bool
        var description: String {
            "\(backend.rawValue) interceptor:\(interceptor) coordinator:\(coordinator)"
        }
    }

    static let containerCases: [ContainerCase] = Backend.allCases.flatMap { backend in
        [true, false].map { ContainerCase(backend: backend, interceptor: $0, coordinator: true) }
    } + [
        // Codex exec merges the interceptor env only with a coordinator.
        ContainerCase(backend: .codexExec, interceptor: true, coordinator: false)
    ]

    @Test(arguments: containerCases)
    func containerLaunchIsTheAppShapedExec(_ testCase: ContainerCase) async throws {
        let fixture = try Self.fixture(coordinator: testCase.coordinator ? ConflictCoordinator() : nil)
        defer {
            try? FileManager.default.removeItem(atPath: fixture.worktree)
            try? FileManager.default.removeItem(atPath: fixture.socket)
        }
        let container = Self.container(
            fixture, label: "\(testCase.backend.rawValue)-\(testCase.interceptor)",
            interceptor: testCase.interceptor)
        let run = Self.run(testCase.backend, container: container, worktree: fixture.worktree)
        await Self.drive(Self.make(testCase.backend, fixture), run)

        let recorder = fixture.host.recorder
        // Lifecycle: one prepare with the run's lease (its socket noted for host shells), one launch
        // in that workspace, one release, and nothing left held.
        let prepared = try #require(recorder.prepared.first)
        #expect(recorder.prepared.count == 1)
        #expect(prepared.placement == .container(container))
        #expect(prepared.containerName == container.name)
        #expect(prepared.hostShellSocketPath == fixture.socket)
        #expect(prepared.leaseID != nil)
        let launch = try #require(recorder.launches.first)
        #expect(recorder.launches.count == 1)
        #expect(launch.workspace.leaseID == prepared.leaseID)
        #expect(launch.user == nil)
        #expect(launch.spec.stdinMode == .pipe)
        #expect(recorder.released.count == 1)
        #expect(recorder.released.first?.0.leaseID == prepared.leaseID)
        #expect(fixture.host.base.workspaceExecAdapter.adapter.heldLeaseCount == 0)

        // The seam: the engine got exactly the app-shaped exec.
        let (name, exec) = try #require(await fixture.engine.execs.first)
        #expect(await fixture.engine.execs.count == 1)
        #expect(name == container.name)
        let expected = Self.appShapedExec(launch, container: container)
        #expect(exec.argv == expected.argv)
        #expect(exec.env == expected.env)
        #expect(exec.workdir == expected.workdir)
        #expect(exec.user == expected.user)
        #expect(exec.stdin == expected.stdin)
        #expect(exec.memoryLimitBytes == expected.memoryLimitBytes)
        #expect(exec.env[ContainerSpawnPhaseHooks.environmentKey] == nil)
        #expect(launch.spec.env[ContainerSpawnPhaseHooks.environmentKey] == nil)
        #expect(exec.user == WorkspaceUser(uid: 501, gid: 20))

        // The spec env and argv for this backend.
        let merged = testCase.interceptor
            && (testCase.backend != .codexExec || testCase.coordinator)
        Self.expectContainerShape(
            testCase.backend, exec: exec, launch: launch, run: run, interceptorMerged: merged)

        // Attribution: always the lease owner now. The app-shaped exec bound only an env carrying
        // the session key (the interceptor-merged cases), and there the session agrees.
        #expect(exec.attribution?.sessionID == run.sessionID)
        if merged {
            #expect(expected.attribution?.sessionID == run.sessionID)
        } else {
            #expect(expected.attribution == nil)
        }
        if testCase.backend == .claude {
            #if os(macOS)
            #expect(exec.attribution?.spawnAttemptID != nil)
            #expect(exec.onPhaseReport != nil)
            #endif
        } else {
            #expect(exec.attribution?.spawnAttemptID == nil)
            #expect(exec.onPhaseReport == nil)
        }
    }

    /// The placement decision is the workspace port's (A2 P9 prep): a backend that still holds a
    /// container manager, on a host whose workspace port serves no containers, launches a run that
    /// carries a container spec on the host and never prepares a container.
    @Test(arguments: Backend.allCases)
    func aPortThatServesNoContainersKeepsTheRunOnTheHost(_ backend: Backend) async throws {
        let wired = try Self.fixture()
        defer { try? FileManager.default.removeItem(atPath: wired.worktree) }
        let host = RecordingRuntimeHost(
            base: NucleicRuntimeHost(
                containerManager: nil,
                credentials: NucleicCredentialPort(sources: .init(claude: nil, codexPlan: { nil })),
                conflictCoordinator: wired.coordinator))
        #expect(!host.workspaces.servesContainers)
        let fixture = Fixture(
            engine: wired.engine, manager: wired.manager, host: host,
            coordinator: wired.coordinator, worktree: wired.worktree, socket: wired.socket)
        let script = try Self.recorderScript(in: fixture.worktree)
        let container = Self.container(fixture, label: "noserve-\(backend.rawValue)", interceptor: true)
        let run = Self.run(
            backend, container: container, worktree: fixture.worktree,
            extraEnv: [
                "GOLDEN_ARGV_OUT": (fixture.worktree as NSString).appendingPathComponent("argv.out"),
                "GOLDEN_ENV_OUT": (fixture.worktree as NSString).appendingPathComponent("env.out"),
            ])
        await Self.drive(Self.make(backend, fixture, executable: script), run)
        #expect(host.recorder.prepared.isEmpty)
        #expect(host.recorder.launches.isEmpty)
        #expect(await fixture.engine.execs.isEmpty)
    }

    static func expectContainerShape(
        _ backend: Backend, exec: WorkspaceExec, launch: RecordingWorkspaces.Launch, run: RunSpec,
        interceptorMerged: Bool
    ) {
        let env = exec.env
        // The spec's env, then the run's over it.
        #expect(env["SPEC_ENV"] == "spec")
        #expect(env["RUN_ENV"] == "run")
        #expect(env["SHARED_ENV"] == "run")
        for key in interceptorKeys {
            #expect((env[key] != nil) == interceptorMerged, "\(backend) \(key)")
        }
        if interceptorMerged {
            #expect(env[NucleicExecConventions.sessionIDKey] == run.sessionID.rawValue)
        }
        // The workspace's instrumentation env added no key the backend had not merged itself (a
        // backend may override one, e.g. Grok's hook env; the spec's value wins either way).
        for key in launch.workspace.instrumentationEnv.keys {
            #expect(launch.spec.env[key] != nil, "\(backend) \(key)")
        }
        let argv = exec.argv
        switch backend {
        case .claude:
            #expect(argv.first == "claude")
            #expect(Array(argv.dropFirst().prefix(6)) == [
                "-p", "--output-format", "stream-json", "--input-format", "stream-json", "--verbose",
            ])
            #expect(argv.contains("--mcp-config"))
            #expect(argv.contains("--permission-prompt-tool"))
            #expect(argv.contains(MCPApprovalServer.qualifiedToolName))
        case .codexAppServer:
            #expect(argv.first == "codex")
            #expect(argv.last == "app-server")
            // The bearer token rides the env under the lease's variable, never argv.
            #expect(env.values.contains { $0.count >= 16 && argv.contains($0) } == false)
        case .codexExec:
            #expect(argv.first == "codex")
            if let exec = argv.lastIndex(of: "exec") {
                #expect(Array(argv[exec...].prefix(3)) == ["exec", "--json", "--skip-git-repo-check"])
                #expect(argv.last?.hasSuffix("golden") == true)
            } else {
                Issue.record("codex exec argv has no exec subcommand")
            }
            if let cwd = argv.firstIndex(of: "-C") {
                #expect(argv[cwd + 1] == run.worktree)
            } else {
                Issue.record("codex exec argv has no -C")
            }
        case .grokBuild:
            #expect(argv.first == "grok")
        case .acp:
            #expect(argv == ["golden-acp", "acp", "--golden"])
        }
    }

    // MARK: Host placement

    /// A script that writes its argv and environment where the run's env says, so a host launch's
    /// shape is observable without a real agent.
    static func recorderScript(in directory: String) throws -> String {
        let path = (directory as NSString).appendingPathComponent("record-launch.sh")
        let script = """
            #!/bin/sh
            printf '%s\\n' "$@" > "$GOLDEN_ARGV_OUT"
            env > "$GOLDEN_ENV_OUT"
            exit 0
            """
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    @Test(arguments: Backend.allCases)
    func hostLaunchNeverReachesTheWorkspacePort(_ backend: Backend) async throws {
        let fixture = try Self.fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.worktree) }
        let script = try Self.recorderScript(in: fixture.worktree)
        let argvOut = (fixture.worktree as NSString).appendingPathComponent("argv.out")
        let envOut = (fixture.worktree as NSString).appendingPathComponent("env.out")
        let run = Self.run(
            backend, container: nil, worktree: fixture.worktree,
            extraEnv: ["GOLDEN_ARGV_OUT": argvOut, "GOLDEN_ENV_OUT": envOut])
        await Self.drive(Self.make(backend, fixture, executable: script), run)

        let recorder = fixture.host.recorder
        #expect(recorder.prepared.isEmpty)
        #expect(recorder.launches.isEmpty)
        #expect(recorder.released.isEmpty)
        #expect(await fixture.engine.execs.isEmpty)

        let argv = try String(contentsOfFile: argvOut, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            .dropLast()
        let env = try String(contentsOfFile: envOut, encoding: .utf8)
        #expect(env.contains("RUN_ENV=run"))
        #expect(env.contains("SHARED_ENV=run"))
        #expect(!env.contains("SPEC_ENV="))
        #expect(!env.contains(ContainerSpawnPhaseHooks.environmentKey))
        switch backend {
        case .claude:
            #expect(Array(argv.prefix(6)) == [
                "-p", "--output-format", "stream-json", "--input-format", "stream-json", "--verbose",
            ])
        case .codexAppServer:
            #expect(argv.last == "app-server")
        case .codexExec:
            #expect(argv.contains("exec"))
            #expect(argv.contains("--json"))
        case .grokBuild:
            #expect(!argv.isEmpty)
        case .acp:
            #expect(Array(argv) == ["acp", "--golden"])
        }
    }
}
#endif
