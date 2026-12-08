import Foundation
import Testing

@testable import NucleicCore

/// `BackendID.forModel` is the single source of truth that lets the model picker double as
/// the backend selector — and, in the UI layer, drives the per-model effort cap + the
/// "Reasoning"/"Effort" label. Lock the mapping.
@Suite struct BackendRoutingTests {
    @Test func claudeModelsRouteToClaudeCode() {
        #expect(BackendID.forModel("claude-fable-5-2") == .claudeCode)
        #expect(BackendID.forModel("claude-opus-4-8[1m]") == .claudeCode)
        #expect(BackendID.forModel("claude-opus-4-8") == .claudeCode)
        #expect(BackendID.forModel("claude-sonnet-4-6") == .claudeCode)
        #expect(BackendID.forModel("claude-haiku-4-5") == .claudeCode)
    }

    @Test func acpWrapperModelsRouteToTheirBackends() {
        #expect(BackendID.forModel("opencode") == .opencode)
        // `opencode` and `openclaw` share an `openc` stem — `forModel` matches by prefix, so guard
        // that neither SKU is swallowed by the other's branch.
        #expect(BackendID.forModel("openclaw") == .openclaw)
        #expect(BackendID.forModel("OpenClaw") == .openclaw)  // case-insensitive
        #expect(BackendID.forModel("hermes") == .hermes)
        #expect(BackendID.forModel("cursor-agent") == .cursorAgent)
        #expect(BackendID.forModel("Cursor-Agent") == .cursorAgent)  // case-insensitive
        #expect(BackendID.forModel("antigravity") == .antigravity)
        #expect(BackendID.forModel("Antigravity") == .antigravity)  // case-insensitive
        #expect(BackendID.forModel("acp-agent") == .acp)
    }

    /// Every offered SKU must resolve to a backend, and each ACP wrapper SKU's `ACPAgent` profile
    /// must round-trip back to the same backend — the two sources of truth agree.
    @Test func everyACPAgentProfileRoundTrips() {
        for agent in ACPAgent.configured {
            #expect(BackendID.forModel(agent.sku) == agent.backend)
            #expect(ACPAgent.forBackend(agent.backend)?.sku == agent.sku)
        }
    }

}
