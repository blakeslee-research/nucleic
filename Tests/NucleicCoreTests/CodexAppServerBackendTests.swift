import Testing

@testable import NucleicCore

/// Provider approval callbacks remain client-reviewed; Nucleic owns policy and presentation.
@Suite struct CodexAppServerBackendTests {
    @Test func autoModeStillRoutesReviewToNucleic() {
        #expect(CodexAppServerBackend.approvalsReviewer(autoApprove: true) == "user")
    }

    @Test func resumePreservesPlatformToolCapabilities() {
        let resume = ResumeSpec(
            sessionID: SessionID(rawValue: "resume-tools"), backendSessionID: "thread-1",
            worktree: "/repo", allowHostExec: true, allowMacVMExec: true,
            allowMacVMComputer: true, allowLinuxVMExec: true,
            allowLinuxVMComputer: true, allowAgentContainers: true)
        let run = CodexAppServerBackend.runSpec(resuming: resume)
        #expect(run.allowHostExec)
        #expect(run.allowMacVMExec)
        #expect(run.allowMacVMComputer)
        #expect(run.allowLinuxVMExec)
        #expect(run.allowLinuxVMComputer)
        #expect(run.allowAgentContainers)
    }

    @Test func commonAutoPolicyNeverApprovesDestructiveUnknownOrQuestions() {
        #expect(NucleicApprovalPolicy.shouldAutoApprove(autoApprove: true, risk: .write))
        #expect(!NucleicApprovalPolicy.shouldAutoApprove(autoApprove: true, risk: .destructive))
        #expect(!NucleicApprovalPolicy.shouldAutoApprove(autoApprove: true, risk: .unknown))
        #expect(!NucleicApprovalPolicy.shouldAutoApprove(
            autoApprove: true, risk: .write, requiresExplicitUserDecision: true))
        #expect(!NucleicApprovalPolicy.shouldAutoApprove(autoApprove: false, risk: .write))
    }

    @Test func interactiveModeSelectsUserReviewer() {
        #expect(CodexAppServerBackend.approvalsReviewer(autoApprove: false) == "user")
    }

    @Test func acceptsSolProWireEffortAndRejectsUnknownValues() {
        #expect(CodexAppServerBackend.acceptedReasoningEffort(
            "ultra", model: "gpt-5.6-sol", codexPro: true) == "ultra")
        #expect(CodexAppServerBackend.acceptedReasoningEffort(
            "ultra", model: "gpt-5.6-sol", codexPro: false) == nil)
        #expect(CodexAppServerBackend.acceptedReasoningEffort(
            "ultra", model: "gpt-5.6-terra", codexPro: true) == nil)
        #expect(CodexAppServerBackend.acceptedReasoningEffort(
            "pro", model: "gpt-5.6-sol", codexPro: true) == nil)
        #expect(CodexAppServerBackend.acceptedReasoningEffort(
            "unknown", model: "gpt-5.6-sol", codexPro: true) == nil)
    }
}
