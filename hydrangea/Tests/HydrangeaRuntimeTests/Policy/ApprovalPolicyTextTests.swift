import Foundation
import HydrangeaProtocol
import HydrangeaTestSupport
import Testing

@testable import HydrangeaRuntime

/// The approval policy's title and detail (platform plan A2, P7 follow-up): defaulted requirements,
/// so a host that supplies none gets the shared tools' text, and a host that overrides them is
/// reached through the existential a backend holds.
@Suite struct ApprovalPolicyTextTests {
    private struct Override: HydrangeaApprovalPolicy {
        func risk(toolName: String, input: JSONValue) -> Risk { .write }
        func requiresExplicitUserDecision(toolName: String, input: JSONValue) -> Bool { false }
        func title(toolName: String, input: JSONValue) -> String { "host title for \(toolName)" }
        func detail(toolName: String, input: JSONValue) -> String { "host detail for \(toolName)" }
    }

    @Test func defaultsAreTheSharedToolsTextThenTheToolNameAndPrettyInput() {
        let policy: any HydrangeaApprovalPolicy = FakeApprovalPolicy()
        let bash = JSONValue.object(["command": .string("rm -rf build/")])
        #expect(
            policy.title(toolName: "Bash", input: bash)
                == GenericRiskClassifier.title(toolName: "Bash", input: bash))
        #expect(policy.detail(toolName: "Bash", input: bash) == "rm -rf build/")
        let host = JSONValue.object(["path": .string("a.md")])
        #expect(policy.title(toolName: "host_tool", input: host) == "host_tool")
        #expect(
            policy.detail(toolName: "host_tool", input: host)
                == GenericRiskClassifier.fallbackDetail(host))
        #expect(policy.detail(toolName: "host_tool", input: .object([:])).isEmpty)
    }

    @Test func anOverrideIsReachedThroughTheExistential() {
        let policy: any HydrangeaApprovalPolicy = Override()
        #expect(policy.title(toolName: "x", input: .null) == "host title for x")
        #expect(policy.detail(toolName: "x", input: .null) == "host detail for x")
        // The auto-approve helper is unchanged by the new requirements.
        #expect(policy.shouldAutoApprove(autoApprove: true, toolName: "x", input: .null))
    }

    @Test func wordBoundaryClipNeverSplitsAWord() {
        #expect(WordBoundaryClip.clip("Fix The Authentication Middleware Layer", max: 30) == "Fix The Authentication")
        #expect(WordBoundaryClip.clip("  short  ", max: 30) == "short")
        #expect(WordBoundaryClip.clip("Supercalifragilisticexpialidocious", max: 10) == "Supercalif")
        #expect(WordBoundaryClip.clip("exactly ten", max: 11) == "exactly ten")
    }
}
