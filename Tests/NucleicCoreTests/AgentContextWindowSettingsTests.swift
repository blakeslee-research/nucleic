import Foundation
import Testing

@testable import NucleicCore

@Suite struct AgentContextWindowSettingsTests {
    @Test func defaultsOffLeavesEveryHarnessUnchanged() {
        let defaults = isolatedDefaults()

        #expect(AgentContextWindowSettings.codexLaunchArguments(
            for: "gpt-6.1-sol", defaults: defaults).isEmpty)
        #expect(AgentContextWindowSettings.claudeLaunchArguments(
            for: "gpt-6.1-sol", defaults: defaults).isEmpty)
    }

    @Test func enabledSolGetsMatchingCodexAndClaudeCompactionBudgets() {
        let defaults = isolatedDefaults()
        defaults.set(
            true, forKey: AgentContextWindowSettings.gpt6SolOneMillionEnabledKey)

        #expect(AgentContextWindowSettings.codexLaunchArguments(
            for: "gpt-6.1-sol", defaults: defaults) == [
                "-c", "model_context_window=1000000",
                "-c", "model_auto_compact_token_limit=900000",
            ])
        #expect(AgentContextWindowSettings.claudeLaunchArguments(
            for: "gpt-6.1-sol", defaults: defaults) == [
                "--autocompact", "900000",
            ])
    }

    @Test func enabledSettingNeverLeaksToAnotherModel() {
        let defaults = isolatedDefaults()
        defaults.set(
            true, forKey: AgentContextWindowSettings.gpt6SolOneMillionEnabledKey)

        for model in ["gpt-6-astra", "gpt-6-luna", "gpt-5.5", "claude-opus-5-5"] {
            #expect(!AgentContextWindowSettings.usesOneMillionContext(
                for: model, defaults: defaults))
            #expect(AgentContextWindowSettings.codexLaunchArguments(
                for: model, defaults: defaults).isEmpty)
            #expect(AgentContextWindowSettings.claudeLaunchArguments(
                for: model, defaults: defaults).isEmpty)
        }
    }

    @Test func claudeOneMillionModelsFollowTheCLIDefaultUntilOptedIn() {
        let defaults = isolatedDefaults()

        for model in [
            "claude-opus-5-5", "claude-fable-5-2", "claude-sonnet-5-5", "claude-haiku-5-5",
            "claude-opus-4-8[1m]",
        ] {
            #expect(AgentContextWindowSettings.isClaudeOneMillionModel(model))
            // Off: nothing passed, so Claude Code's own 400K "auto" applies.
            #expect(AgentContextWindowSettings.claudeLaunchArguments(
                for: model, defaults: defaults).isEmpty)
        }

        defaults.set(true, forKey: AgentContextWindowSettings.claudeOneMillionEnabledKey)
        #expect(AgentContextWindowSettings.claudeLaunchArguments(
            for: "claude-opus-5-5", defaults: defaults) == ["--autocompact", "1000000"])
    }

    @Test func orchestraAlwaysGetsOneMillionOnClaudeOneMillionModels() {
        let defaults = isolatedDefaults()

        #expect(AgentContextWindowSettings.claudeLaunchArguments(
            for: "claude-opus-5-5", orchestra: true, defaults: defaults)
            == ["--autocompact", "1000000"])
        #expect(AgentContextWindowSettings.claudeLaunchArguments(
            for: "claude-sonnet-5-5", orchestra: true, defaults: defaults)
            == ["--autocompact", "1000000"])
    }

    @Test func claudeOneMillionNeverReachesSmallerWindowsOrOtherProviders() {
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: AgentContextWindowSettings.claudeOneMillionEnabledKey)

        for model in ["claude-opus-4-8", "claude-haiku-4-5", "gpt-6-astra", "grok-build", nil] {
            #expect(!AgentContextWindowSettings.isClaudeOneMillionModel(model))
            #expect(AgentContextWindowSettings.claudeLaunchArguments(
                for: model, orchestra: true, defaults: defaults).isEmpty)
        }
        // The Claude setting doesn't opt Sol in; Sol keeps its own toggle and 900K point.
        #expect(AgentContextWindowSettings.claudeLaunchArguments(
            for: "gpt-6.1-sol", orchestra: true, defaults: defaults).isEmpty)
    }

    private func isolatedDefaults() -> UserDefaults {
        UserDefaults(suiteName: "AgentContextWindowSettingsTests.\(UUID().uuidString)")!
    }
}
