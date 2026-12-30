import Foundation
import Testing

@testable import NucleicCore

@Suite struct HarnessRoutingTests {
    @Test func gptToggleRoutesOnlyCodexFamilyModels() {
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: ContainerServiceSettings.gptViaClaudeEnabledKey)

        for sku in [
            "gpt-6-astra", "gpt-6.1-sol", "gpt-6-luna", "gpt-5.5",
            "gpt-5.4", "gpt-5.4-mini", "o3", "o4-mini", "future-codex-model",
        ] {
            #expect(routed(sku, defaults: defaults) == .claudeCode)
        }
        for sku in [
            "grok-4.7", "grok-build", "claude-opus-5-6", "claude-sonnet-5-6",
            "claude-opus-5-5", "claude-haiku-4-5",
        ] {
            #expect(routed(sku, defaults: defaults) == BackendID.forModel(sku))
        }
    }

    private func routed(_ model: String?, defaults: UserDefaults) -> BackendID? {
        HarnessRouting.resolvedBackend(forModel: model, defaults: defaults, environment: [:])
    }

    private func isolatedDefaults() -> UserDefaults {
        UserDefaults(suiteName: "HarnessRoutingTests.\(UUID().uuidString)")!
    }
}
