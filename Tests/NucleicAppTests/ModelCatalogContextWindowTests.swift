import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

@Suite("Claude context window")
struct ModelCatalogContextWindowTests {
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
