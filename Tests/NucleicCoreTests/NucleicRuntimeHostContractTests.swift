import Foundation
import HydrangeaTestSupport
import Testing

@testable import NucleicCore

/// Nucleic's runtime-port adapters against the SDK's shared contract (`RuntimePortContract`, the
/// same checks `FakeRuntimeHost` passes in `HydrangeaRuntimeTests`). Approvals only so far; the
/// other concerns join as their adapters land.
@Suite("Nucleic runtime-host contract")
struct NucleicRuntimeHostContractTests {
    @Test func approvalCoordinatorMeetsTheBrokerContract() async {
        #expect(await RuntimePortContract.checkApprovalBroker { ApprovalCoordinator() } == [])
    }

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
}
