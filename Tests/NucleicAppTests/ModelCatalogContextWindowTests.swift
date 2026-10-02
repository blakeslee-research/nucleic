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

    private func isolatedDefaults() -> UserDefaults {
        UserDefaults(suiteName: "ModelCatalogContextWindowTests.\(UUID().uuidString)")!
    }
}
