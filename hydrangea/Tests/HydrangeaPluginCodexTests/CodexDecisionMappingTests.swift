import Testing

import HydrangeaProtocol
import HydrangeaRuntime

@testable import HydrangeaPluginCodex

/// `Decision` → Codex app-server approval reply (ADAPTERS §2.4). The review-decision
/// enum (`accept`/`acceptForSession`/`decline`/`cancel`) is source-confirmed.
@Suite struct CodexDecisionMappingTests {
    @Test func reviewDecisionEnum() {
        #expect(CodexDecisionMapping.reviewDecision(for: .allow()) == "accept")
        #expect(CodexDecisionMapping.reviewDecision(for: .allowAlways(.session)) == "acceptForSession")
        #expect(CodexDecisionMapping.reviewDecision(for: .allowAlways(.toolName)) == "acceptForSession")
        #expect(CodexDecisionMapping.reviewDecision(for: .deny(reason: "no")) == "decline")
        #expect(CodexDecisionMapping.reviewDecision(for: .cancelRun) == "cancel")
    }
}
