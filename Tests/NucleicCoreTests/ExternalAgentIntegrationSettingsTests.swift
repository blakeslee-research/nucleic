import Foundation
import Testing

@testable import NucleicCore

@Suite struct ExternalAgentIntegrationSettingsTests {

    @Test func defaultsKeepSkillsButRequireOptInForMCPAndPlugins() {
        let defaults = isolatedDefaults()

        #expect(
            ExternalAgentIntegrationSettings.allows(
                .skills, model: "claude-sonnet-5-5", defaults: defaults))
        #expect(
            ExternalAgentIntegrationSettings.allows(
                .plugins, model: "gpt-5.4", defaults: defaults) == false)
        #expect(
            ExternalAgentIntegrationSettings.allows(
                .mcp, model: "claude-sonnet-5-5", defaults: defaults) == false)
    }

    private func isolatedDefaults() -> UserDefaults {
        UserDefaults(suiteName: "ExternalAgentIntegrationSettingsTests.\(UUID().uuidString)")!
    }
}
