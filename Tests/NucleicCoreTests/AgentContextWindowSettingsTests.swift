import Foundation
import Testing

@testable import NucleicCore

@Suite struct AgentContextWindowSettingsTests {
    @Test func defaultsOffLeavesEveryHarnessUnchanged() {
        let defaults = isolatedDefaults()

        #expect(AgentContextWindowSettings.codexLaunchArguments(
            for: "gpt-5.6-sol", defaults: defaults).isEmpty)
        #expect(AgentContextWindowSettings.claudeLaunchArguments(
            for: "gpt-5.6-sol", defaults: defaults).isEmpty)
    }

    @Test func enabledSolGetsMatchingCodexAndClaudeCompactionBudgets() {
        let defaults = isolatedDefaults()
        defaults.set(
            true, forKey: AgentContextWindowSettings.gpt56SolOneMillionEnabledKey)

        #expect(AgentContextWindowSettings.codexLaunchArguments(
            for: "gpt-5.6-sol", defaults: defaults) == [
                "-c", "model_context_window=1000000",
                "-c", "model_auto_compact_token_limit=900000",
            ])
        #expect(AgentContextWindowSettings.claudeLaunchArguments(
            for: "gpt-5.6-sol", defaults: defaults) == [
                "--autocompact", "900000",
            ])
    }

    @Test func enabledSettingNeverLeaksToAnotherModel() {
        let defaults = isolatedDefaults()
        defaults.set(
            true, forKey: AgentContextWindowSettings.gpt56SolOneMillionEnabledKey)

        for model in ["gpt-5.6-terra", "gpt-5.6-luna", "gpt-5.5", "claude-opus-5"] {
            #expect(!AgentContextWindowSettings.usesOneMillionContext(
                for: model, defaults: defaults))
            #expect(AgentContextWindowSettings.codexLaunchArguments(
                for: model, defaults: defaults).isEmpty)
            #expect(AgentContextWindowSettings.claudeLaunchArguments(
                for: model, defaults: defaults).isEmpty)
        }
    }

    private func isolatedDefaults() -> UserDefaults {
        UserDefaults(suiteName: "AgentContextWindowSettingsTests.\(UUID().uuidString)")!
    }
}
