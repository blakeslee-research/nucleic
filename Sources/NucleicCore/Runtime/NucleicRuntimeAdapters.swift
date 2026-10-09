import Foundation

// Nucleic's implementations of the SDK runtime-host ports (hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md
// §3, checklist step 6). The approvals concern is here; the credential, workspace, tool-endpoint,
// supervision and edit-gate adapters and the `NucleicRuntimeHost` composition are still to come.
// Nothing passes these to the backends yet: A2 swaps them in one concern at a time.

/// The coordinator already has the broker's exact shape; its `ResolveOutcome` is the SDK type.
extension ApprovalCoordinator: HydrangeaApprovalBroker {}

/// Nucleic's approval policy behind the SDK port: risk from `RiskClassifier`, explicit-decision
/// calls from `NucleicApprovalPolicy`. The port's `shouldAutoApprove` then agrees with
/// `NucleicApprovalPolicy.shouldAutoApprove` call for call.
public struct NucleicApprovalPolicyAdapter: HydrangeaApprovalPolicy {
    public init() {}

    public func risk(toolName: String, input: JSONValue) -> Risk {
        RiskClassifier.classify(toolName: toolName, input: input)
    }

    public func requiresExplicitUserDecision(toolName: String, input: JSONValue) -> Bool {
        NucleicApprovalPolicy.requiresExplicitUserDecision(toolName: toolName, input: input)
    }
}
