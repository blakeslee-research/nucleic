import Foundation
import Testing

@testable import NucleicCore

@Suite struct HarnessRoutingTests {
    private let catalogSKUs = [
        "claude-opus-5-5",
        "claude-fable-5-2",
        "claude-opus-4-8[1m]",
        "claude-opus-4-8",
        "claude-sonnet-5-5",
        "claude-sonnet-4-6",
        "claude-haiku-5-5",
        "claude-haiku-4-5",
        "gpt-6-astra",
        "gpt-6.1-sol",
        "gpt-6-luna",
        "gpt-5.5",
        "gpt-5.4",
        "gpt-5.4-mini",
        "grok-4.7",
        "grok-build",
        "opencode",
        "openclaw",
        "hermes",
        "cursor-agent",
        "antigravity",
        "gemini-4-neon",
        "gemini-4-carbon",
        "gemini-4-hydrogen",
        "acp-agent",
    ]

    @Test func defaultsOffPreservesProviderBackendForEveryCatalogSKU() {
        let defaults = isolatedDefaults()
        for sku in catalogSKUs {
            #expect(
                HarnessRouting.resolvedBackend(
                    forModel: sku, defaults: defaults, environment: [:])
                    == BackendID.forModel(sku))
        }
    }

    @Test func gptToggleRoutesOnlyCodexFamilyModels() {
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: ContainerServiceSettings.gptViaClaudeEnabledKey)

        for sku in [
            "gpt-6-astra", "gpt-6.1-sol", "gpt-6-luna", "gpt-5.5",
            "gpt-5.4", "gpt-5.4-mini", "o3", "o4-mini", "future-codex-model",
        ] {
            #expect(routed(sku, defaults: defaults) == .claudeCode)
        }
        for sku in ["grok-4.7", "grok-build", "claude-opus-5-5", "claude-haiku-4-5"] {
            #expect(routed(sku, defaults: defaults) == BackendID.forModel(sku))
        }
    }

    @Test func grokToggleRoutesOnlyGrokModels() {
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: ContainerServiceSettings.grokViaClaudeEnabledKey)

        for sku in ["grok-4.7", "grok-build"] {
            #expect(routed(sku, defaults: defaults) == .claudeCode)
        }
        for sku in ["gpt-6.1-sol", "gpt-5.5", "gpt-5.4-mini", "claude-opus-5-5"] {
            #expect(routed(sku, defaults: defaults) == BackendID.forModel(sku))
        }
    }

    @Test func bothTogglesRouteBothProviderFamilies() {
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: ContainerServiceSettings.gptViaClaudeEnabledKey)
        defaults.set(true, forKey: ContainerServiceSettings.grokViaClaudeEnabledKey)

        for sku in ["gpt-6.1-sol", "gpt-5.5", "gpt-5.4-mini", "grok-4.7", "grok-build"] {
            #expect(routed(sku, defaults: defaults) == .claudeCode)
        }
        #expect(routed("claude-sonnet-5-5", defaults: defaults) == .claudeCode)
    }

    @Test func injectedEnvironmentOverridesDefaultsWithoutMutatingProcessState() {
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: ContainerServiceSettings.gptViaClaudeEnabledKey)

        #expect(
            HarnessRouting.resolvedBackend(
                forModel: "gpt-6.1-sol",
                defaults: defaults,
                environment: [HarnessRouting.gptViaClaudeEnvironmentKey: "off"])
                == .codex)
        #expect(
            HarnessRouting.resolvedBackend(
                forModel: "grok-build",
                defaults: defaults,
                environment: [HarnessRouting.grokViaClaudeEnvironmentKey: "yes"])
                == .claudeCode)
    }

    @Test func nilAndUnknownModelsPassThrough() {
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: ContainerServiceSettings.gptViaClaudeEnabledKey)
        defaults.set(true, forKey: ContainerServiceSettings.grokViaClaudeEnabledKey)

        #expect(routed(nil, defaults: defaults) == nil)
        #expect(routed("mystery-model", defaults: defaults) == nil)
    }

    private func routed(_ model: String?, defaults: UserDefaults) -> BackendID? {
        HarnessRouting.resolvedBackend(forModel: model, defaults: defaults, environment: [:])
    }

    private func isolatedDefaults() -> UserDefaults {
        UserDefaults(suiteName: "HarnessRoutingTests.\(UUID().uuidString)")!
    }
}
