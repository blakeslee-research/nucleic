import Foundation
import HydrangeaTestSupport
import Testing

@testable import NucleicCore

/// Nucleic's runtime-port adapters against the SDK's shared contract (`RuntimePortContract`, the
/// same checks `FakeRuntimeHost` passes in `HydrangeaRuntimeTests`): every concern on its own, then
/// the composed `NucleicRuntimeHost`. Each concern also gets the checks that only the real service
/// can answer (a real process, a real HTTP request to the leased server, a real arbiter).
@Suite("Nucleic runtime-host contract")
struct NucleicRuntimeHostContractTests {
    private let session = SessionID(rawValue: "runtime-host-session")

    private static let containerSpec = ContainerSpec(
        name: "runtime-host-container", image: "image", mounts: [], workdir: "/w", env: [:],
        idleTimeout: 60, agentHomeStaging: "/staging", agentHomeWritable: "/writable",
        role: .sessionContainer)

    // MARK: Approvals

    /// The port's auto-approve rule, fed by the adapter, agrees with Nucleic's own rule call for
    /// call, including the content-gated publish and the explicit-decision tools.
    @Test func policyAdapterAgreesWithNucleicApprovalPolicy() {
        let adapter = NucleicApprovalPolicyAdapter()
        let calls: [(String, JSONValue)] = [
            ("Read", .object(["file_path": .string("/repo/a.swift")])),
            ("Bash", .object(["command": .string("ls -la")])),
            ("Bash", .object(["command": .string("git push origin main")])),
            ("Bash", .object(["command": .string("rm -rf /")])),
            (AskUserQuestion.toolName, .object([:])),
            ("SomeUnknownTool", .null),
        ]
        for (toolName, input) in calls {
            let risk = RiskClassifier.classify(toolName: toolName, input: input)
            #expect(adapter.risk(toolName: toolName, input: input) == risk)
            for autoApprove in [false, true] {
                let expected = NucleicApprovalPolicy.shouldAutoApprove(
                    autoApprove: autoApprove, risk: risk,
                    requiresExplicitUserDecision: NucleicApprovalPolicy.requiresExplicitUserDecision(
                        toolName: toolName, input: input))
                #expect(
                    adapter.shouldAutoApprove(autoApprove: autoApprove, toolName: toolName, input: input)
                        == expected, "\(toolName) \(input) auto=\(autoApprove)")
            }
        }
    }

    // MARK: Credentials

    private func credentialPort(_ seed: CredentialContractSeed) -> NucleicCredentialPort {
        NucleicCredentialPort(
            sources: .init(
                claudeAccessToken: { seed.claudeToken }, codexPlan: { seed.codexPlan },
                hostAnthropicAPIKey: { nil }))
    }

    @Test func credentialPortMeetsTheContract() async {
        let failures = await RuntimePortContract.checkCredentials { credentialPort($0) }
        #expect(failures == [])
    }

    // MARK: Workspace exec

    // MARK: Tool endpoint

    private actor Seen {
        var shell: [ShellObservation] = []
        func add(_ observations: [ShellObservation]) { shell += observations }
    }

    private actor Latch {
        private var on = false
        func trip() { on = true }
        func isTripped() -> Bool { on }
    }

    // MARK: Process supervision

    // MARK: Edit gate

    @MainActor
    private final class ContractArbiter: ConflictArbiter {
        var held: Set<String>
        var outOfScope: Set<String>
        var forced: ArbitrationOutcome?
        private(set) var gitOps: [[String]] = []
        private(set) var ghOps: [[String]] = []
        private(set) var commands: [MCPApprovalServer.CommandReportCall] = []
        private(set) var shellCalls: [[MCPApprovalServer.ShellReportCall]] = []

        init(held: Set<String> = [], outOfScope: Set<String> = []) {
            self.held = held
            self.outOfScope = outOfScope
        }

        func arbitrate(
            sessionID: SessionID, task: String, files: [String], toolUseID: String?
        ) async -> ArbitrationOutcome {
            if let forced { return forced }
            return ArbitrationOutcome(files.contains(where: held.contains) ? .cancelled : .noConflict)
        }
        func projectMisrouteTarget(sessionID: SessionID, paths: [String]) async -> ProjectMisrouteMatch? {
            guard let path = paths.first(where: outOfScope.contains) else { return nil }
            return ProjectMisrouteMatch(
                targetProjectID: ProjectID(rawValue: "other"), targetProjectName: "Other",
                targetRoot: "/contract/other-project", evidencePath: path)
        }
        func observeGitOp(sessionID: SessionID, argv: [String], exitCode: Int) async {
            gitOps.append(argv)
        }
        func observeGhOp(sessionID: SessionID, argv: [String], exitCode: Int) async {
            ghOps.append(argv)
        }
        func observeCommand(sessionID: SessionID, call: MCPApprovalServer.CommandReportCall) async {
            commands.append(call)
        }
        func observeShellEvents(
            sessionID: SessionID, calls: [MCPApprovalServer.ShellReportCall]
        ) async {
            shellCalls.append(calls)
        }
        func beginHostCommand(sessionID: SessionID, command: String, override: Bool) async
            -> HostCommandClearance
        { .clear }
        func endHostCommand(sessionID: SessionID) async {}
        func enqueueHostCommandWait(sessionID: SessionID, command: String) async {}
        func claimQueuedHostCommand(sessionID: SessionID, command: String) async
            -> HostCommandClearance
        { .clear }
        func dequeueHostCommandWait(sessionID: SessionID) async {}
    }

    /// The coordinator holds its arbiter weakly, so the factory parks each one here.
    private final class ArbiterKeeper: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [AnyObject] = []
        func keep(_ object: AnyObject) { lock.withLock { kept.append(object) } }
    }

    @Test func conflictCoordinatorMeetsTheEditGateContract() async {
        let keeper = ArbiterKeeper()
        let failures = await RuntimePortContract.checkEditGate { scenario in
            let arbiter = await ContractArbiter(
                held: Set(scenario.heldFiles), outOfScope: Set(scenario.outOfScope))
            let coordinator = ConflictCoordinator()
            await coordinator.setArbiter(arbiter)
            keeper.keep(arbiter)
            return coordinator
        }
        #expect(failures == [])
    }

    // MARK: Shell observation wire shape

    private func samples() -> [MCPApprovalServer.ShellReportCall] {
        let slot = HydrashellPipelineSlot(id: 3, index: 1, length: 4)
        let kinds: [MCPApprovalServer.ShellReportCall.Kind] = [
            .exec(argv: ["git", "status"], cwd: "/repo", exitCode: 0, durationMs: 12, pipeline: nil),
            .exec(argv: ["grep", "x"], cwd: "/repo", exitCode: 1, durationMs: nil, pipeline: slot),
            .execStart(argv: ["make"], cwd: "/repo", elapsedMs: 9_000, pipeline: nil),
            .cd(from: "/repo", to: "/repo/sub"),
            .export(op: "export", names: ["PATH", "HOME"]),
            .redirect(
                op: ">", fd: 1, target: "/tmp/out", bytes: 12, truncated: true, hash: "h",
                previewB64: "aGk="),
            .redirect(
                op: "<<", fd: 0, target: nil, bytes: 0, truncated: false, hash: "", previewB64: ""),
            .cmdsub(bytes: 5, truncated: false, hash: "h2", previewB64: "eA=="),
            .pipe(
                pipelineID: 3, fromIndex: 0, toIndex: 1, fromText: "curl x", toText: "sh",
                bytes: 99, truncated: false, hash: "h3", previewB64: "eQ=="),
            .fallback(reason: "unsupported", input: "coproc"),
            .policy(lever: "legacyShell", value: "1", action: "ignored", note: "env lever"),
            .dropped(count: 17),
        ]
        return kinds.enumerated().map { index, kind in
            MCPApprovalServer.ShellReportCall(
                kind: kind, sessionID: "s1", environment: index.isMultiple(of: 2) ? .agent : nil,
                shellID: "sh1", execToken: index.isMultiple(of: 3) ? index : nil)
        }
    }

    // MARK: Native-gate DTOs keep their wire encodings

    @Test func theSDKGateDTOsEncodeAsTheMCPServerAlwaysDid() {
        let input = JSONValue.object(["command": .string("ls")])
        #expect(
            MCPApprovalServer.Reply.allow(updatedInput: input).wireJSON()
                == #"{"behavior":"allow","updatedInput":{"command":"ls"}}"#)
        #expect(
            MCPApprovalServer.Reply.deny(message: "no").wireJSON()
                == #"{"behavior":"deny","message":"no"}"#)
        #expect(MCPApprovalServer.PreToolUseDecision.allow.wireJSON() == #"{"decision":"allow"}"#)
        #expect(
            MCPApprovalServer.PreToolUseDecision.deny(reason: "held").wireJSON()
                == #"{"decision":"deny","reason":"held"}"#)
        let prompt: MCPApprovalServer.ApprovalCall = PermissionPromptCall(
            toolName: "Bash", input: input, toolUseID: "t")
        #expect(prompt.toolUseID == "t")
    }

    // MARK: The composed host

    private func makeHost(
        conflictCoordinator: ConflictCoordinator? = ConflictCoordinator()
    ) -> NucleicRuntimeHost {
        NucleicRuntimeHost(
            containerManager: nil, credentials: credentialPort(CredentialContractSeed()),
            conflictCoordinator: conflictCoordinator)
    }

    @Test func composedHostRunsEveryConcernContractThroughItsOwnPorts() async {
        let host = makeHost()
        #expect(
            await RuntimePortContract.checkCredentials { seed in
                NucleicRuntimeHost(
                    containerManager: nil, credentials: credentialPort(seed),
                    conflictCoordinator: nil
                ).credentials
            } == [])
        #expect(
            await RuntimePortContract.checkWorkspaceExec(
                { host.workspaces }, runsRealProcesses: true) == [])
        #expect(await RuntimePortContract.checkToolEndpoint { host.toolEndpoint } == [])
        #expect(
            await RuntimePortContract.checkProcessSupervision(
                { host.supervision }, deliversSignals: true) == [])
        let keeper = ArbiterKeeper()
        #expect(
            await RuntimePortContract.checkEditGate { scenario in
                let arbiter = await ContractArbiter(
                    held: Set(scenario.heldFiles), outOfScope: Set(scenario.outOfScope))
                let coordinator = ConflictCoordinator()
                await coordinator.setArbiter(arbiter)
                keeper.keep(arbiter)
                return NucleicRuntimeHost(
                    containerManager: nil, credentials: credentialPort(CredentialContractSeed()),
                    conflictCoordinator: coordinator
                ).editGate!
            } == [])
    }

    // MARK: VM placement (C1 D5)
}

/// The host `AppStore` installs at init, which the headless entry point gets by building the same
/// store.
@MainActor
@Suite("AppStore runtime host", .serialized, .isolatedContainerSettings)
struct AppStoreRuntimeHostTests {
    private func makeStore(coordinator: ConflictCoordinator?) throws -> AppStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("runtime-host-\(UUID().uuidString)")
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        return AppStore(
            database: try GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: now),
            transcriptsDir: dir.appendingPathComponent("transcripts"),
            conflictCoordinator: coordinator,
            codexSubscriptionPlanProvider: { "pro" }, now: now
        ) { _ in
            ScriptedBackend { e, _ in e.emit(.runFinished(RunFinished(outcome: .completed))) }
        }
    }

}
