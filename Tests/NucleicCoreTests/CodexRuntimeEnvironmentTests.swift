import Testing

@testable import NucleicCore

@Suite("Codex in the Nucleic runtime")
struct CodexRuntimeEnvironmentTests {
    private func run(
        model: String? = nil,
        sandbox: SandboxMode? = nil,
        allowHostExec: Bool = false,
        allowMacVMExec: Bool = false,
        allowLinuxVMComputer: Bool = false,
        allowAgentContainers: Bool = false,
        guidance: String? = "provider-neutral guidance",
        worker: Bool = false
    ) -> RunSpec {
        // Its presence — not what it returns — is what marks a run as a machine-spawned worker.
        var askSupervisor: OrchestraAskSupervisorHandler?
        if worker { askSupervisor = { @Sendable _ in .answered("ok") } }
        return RunSpec(
            sessionID: SessionID(rawValue: "codex-runtime"), worktree: "/repo",
            prompt: AgentInput(parts: []), model: model, sandbox: sandbox,
            allowHostExec: allowHostExec, allowMacVMExec: allowMacVMExec,
            allowLinuxVMComputer: allowLinuxVMComputer,
            allowAgentContainers: allowAgentContainers,
            orchestraAskSupervisorHandler: askSupervisor,
            appendSystemPrompt: guidance)
    }

    @Test func containerInstructionsExplainBwrapAndAdvertiseOnlyEnabledExecutionTools() {
        let instructions = CodexRuntimeEnvironment.developerInstructions(
            for: run(allowHostExec: true, allowAgentContainers: true),
            containerized: true) ?? ""

        #expect(instructions.contains("Nucleic Codex runtime"))
        #expect(instructions.contains("`bwrap`"))
        #expect(instructions.contains("not a broken dependency"))
        #expect(instructions.contains("Never try to invoke, install, repair, or diagnose"))
        #expect(instructions.contains("tools actually present in your tool list"))
        #expect(instructions.contains("`copy_artifact`"))
        #expect(instructions.contains("`linux_container`"))
        #expect(instructions.contains("`host_exec`"))
        #expect(!instructions.contains("`mac_vm_exec`"))
        #expect(instructions.hasSuffix("provider-neutral guidance"))
    }

    /// The container contract used to name only *execution* tools, so Codex never learned that a
    /// blocking question tool existed and ended turns with a prose question the user cannot answer.
    /// `nucleic_ask_user` is registered for every non-worker run, so the prompt has to name it.
    @Test func containerInstructionsPointQuestionsAtTheBlockingAskUserTool() {
        let instructions = CodexRuntimeEnvironment.developerInstructions(
            for: run(), containerized: true) ?? ""

        #expect(instructions.contains("`nucleic_ask_user`"))
        #expect(instructions.contains("does not reach anyone"))
        #expect(instructions.contains("`nucleic_review_plan`"))
        #expect(!instructions.contains("`nucleic_ask_supervisor`"))
        // The Codex-only grounding still leads, and the shared guidance still trails it.
        #expect(instructions.hasPrefix("Nucleic Codex runtime"))
        #expect(instructions.hasSuffix("provider-neutral guidance"))
    }

    /// A machine-spawned worker has no user to reach: `registerNucleicTools` gives it
    /// `nucleic_ask_supervisor` *instead of* `nucleic_ask_user`, so the prompt must not advertise a
    /// tool this run was never registered for. Plan review is registered for workers too.
    @Test func workerRunsAreToldToAskTheirSupervisorNotTheUser() {
        let instructions = CodexRuntimeEnvironment.developerInstructions(
            for: run(worker: true), containerized: true) ?? ""

        #expect(instructions.contains("`nucleic_ask_supervisor`"))
        #expect(!instructions.contains("`nucleic_ask_user`"))
        #expect(instructions.contains("`nucleic_review_plan`"))
    }

    @Test func toolSummaryFollowsThePerTurnCapabilities() {
        let names = CodexRuntimeEnvironment.platformToolNames(for: run(
            allowMacVMExec: true, allowLinuxVMComputer: true))

        #expect(names.contains("copy_artifact"))
        #expect(names.contains("mac_vm_exec"))
        #expect(names.contains("mac_vm_control"))
        #expect(names.contains("linux_vm_computer"))
        #expect(names.contains("linux_vm_computer_batch"))
        #expect(names.contains("linux_vm_control"))
        #expect(!names.contains("host_exec"))
        #expect(!names.contains("linux_container"))
    }

    @Test func hostRunsKeepTheirOriginalGuidanceAndRequestedSandbox() {
        let spec = run(sandbox: .readOnly)
        #expect(CodexRuntimeEnvironment.developerInstructions(
            for: spec, containerized: false) == "provider-neutral guidance")
        #expect(CodexRuntimeEnvironment.sandboxMode(
            containerized: false, requested: spec.sandbox) == .readOnly)
    }

    @Test func containerizedExecUsesCodexsExternalSandboxMode() {
        let args = CodexRuntimeEnvironment.execIsolationArgs(
            containerized: true, requested: .workspaceWrite)
        #expect(args == ["--dangerously-bypass-approvals-and-sandbox"])
        #expect(!args.contains("--sandbox"))
    }

    @Test func hostExecRetainsTheRequestedCodexSandboxAndNeverApprovalPolicy() {
        #expect(CodexRuntimeEnvironment.execIsolationArgs(
            containerized: false, requested: .readOnly) == [
                "--sandbox", "read-only", "--ask-for-approval", "never",
            ])
    }

    /// `threadRuntimeParams` feeds both thread/start and thread/resume. Keeping the assertion on the
    /// shared builder prevents a future resume refactor from reviving a persisted workspace sandbox.
    @Test func appServerRuntimeParamsReassertOuterSandboxAndInstructionsOnResume() {
        let params = CodexAppServerBackend.threadRuntimeParams(
            for: run(sandbox: .readOnly, allowHostExec: true),
            isHostRun: false, approvalPolicy: "on-request")

        #expect(params["sandbox"]?.stringValue == "danger-full-access")
        #expect(params["approvalPolicy"]?.stringValue == "on-request")
        #expect(params["approvalsReviewer"]?.stringValue == "user")
        #expect(params["developerInstructions"]?.stringValue?.contains("`bwrap`") == true)
        #expect(params["developerInstructions"]?.stringValue?.contains("`host_exec`") == true)
    }

    /// Codex persists the model in the thread rollout, so a resume that omits it runs whatever the
    /// chat was *created* with — which is what made a mid-session Intelligence-rail move fail to
    /// change the next turn's model. The rail writes `Session.model`, which arrives as
    /// `RunSpec.model` on every turn; it has to ride the params shared by start *and* resume.
    @Test func appServerRuntimeParamsCarryTheSessionsCurrentModelOnResume() {
        let routed = CodexAppServerBackend.threadRuntimeParams(
            for: run(model: "gpt-6.1-sol"), isHostRun: true, approvalPolicy: "on-request")
        #expect(routed["model"]?.stringValue == "gpt-6.1-sol")

        // No session model means "whatever codex defaults to"; don't send an empty override.
        let unset = CodexAppServerBackend.threadRuntimeParams(
            for: run(), isHostRun: true, approvalPolicy: "on-request")
        #expect(unset["model"] == nil)
    }
}
