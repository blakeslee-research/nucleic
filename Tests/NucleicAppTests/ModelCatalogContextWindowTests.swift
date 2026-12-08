import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

@Suite("GPT-6.1 Sol context window")
struct ModelCatalogContextWindowTests {
    @Test func solMeterAndBadgeFollowTheOneMillionContextSetting() {
        let defaults = isolatedDefaults()

        #expect(ModelCatalog.contextWindow(for: "gpt-6.1-sol", defaults: defaults) == 350_000)
        #expect(ModelCatalog.contextBadge(for: "gpt-6.1-sol", defaults: defaults) == nil)

        defaults.set(
            true, forKey: AgentContextWindowSettings.gpt6SolOneMillionEnabledKey)

        #expect(ModelCatalog.contextWindow(for: "gpt-6.1-sol", defaults: defaults) == 1_000_000)
        #expect(ModelCatalog.contextBadge(for: "gpt-6.1-sol", defaults: defaults) == "1M")
        #expect(ModelCatalog.contextWindow(for: "gpt-6-luna", defaults: defaults) == 350_000)
        #expect(ModelCatalog.contextBadge(for: "gpt-6-luna", defaults: defaults) == nil)
    }

    @Test func claudeMeterFollowsTheCompactionWindowAndOrchestra() {
        let defaults = isolatedDefaults()

        #expect(ModelCatalog.contextWindow(for: "claude-opus-5-5", defaults: defaults) == 400_000)
        #expect(ModelCatalog.contextWindow(
            for: "claude-opus-5-5", orchestra: true, defaults: defaults) == 1_000_000)
        #expect(ModelCatalog.contextWindow(for: "claude-opus-4-8", defaults: defaults) == 256_000)

        defaults.set(true, forKey: AgentContextWindowSettings.claudeOneMillionEnabledKey)
        #expect(ModelCatalog.contextWindow(for: "claude-fable-5-2", defaults: defaults) == 1_000_000)
        #expect(ModelCatalog.contextWindow(for: "claude-opus-4-8", defaults: defaults) == 256_000)
    }

    private func isolatedDefaults() -> UserDefaults {
        UserDefaults(suiteName: "ModelCatalogContextWindowTests.\(UUID().uuidString)")!
    }
}
