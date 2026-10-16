import Foundation
import Testing
@testable import NucleicCore

@Suite("StepBoundaryFlag")
struct StepBoundaryFlagTests {
    typealias Setting = ClaudeCodeBackend.Configuration.StepBoundarySetting

    private func scratchDefaults() -> UserDefaults {
        let name = "StepBoundaryFlagTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func defaultsOffWhenUnset() {
        let defaults = scratchDefaults()
        #expect(Setting.compiledDefault == false)
        #expect(Setting.explicitSetting(environment: [:], defaults: defaults) == nil)
        #expect(Setting.resolve(environment: [:], defaults: defaults) == false)
    }

    @Test func onWordsEnable() {
        let defaults = scratchDefaults()
        for word in ["on", "1", "true", "yes", "ON", "True"] {
            #expect(Setting.resolve(environment: [Setting.envKey: word], defaults: defaults))
        }
        defaults.set("on", forKey: Setting.defaultsKey)
        #expect(Setting.resolve(environment: [:], defaults: defaults))
    }

    @Test func offWordsDisable() {
        let defaults = scratchDefaults()
        for word in ["off", "0", "false", "no"] {
            #expect(Setting.explicitSetting(environment: [Setting.envKey: word], defaults: defaults) == false)
        }
    }

    @Test func unrecognizedValueKeepsCompiledDefault() {
        let defaults = scratchDefaults()
        defaults.set("maybe", forKey: Setting.defaultsKey)
        #expect(Setting.explicitSetting(environment: [Setting.envKey: "perhaps"], defaults: defaults) == nil)
        #expect(Setting.resolve(environment: [:], defaults: defaults) == false)
    }

    @Test func environmentWinsOverDefaults() {
        let defaults = scratchDefaults()
        defaults.set("on", forKey: Setting.defaultsKey)
        #expect(Setting.resolve(environment: [Setting.envKey: "off"], defaults: defaults) == false)
        defaults.set("off", forKey: Setting.defaultsKey)
        #expect(Setting.resolve(environment: [Setting.envKey: "on"], defaults: defaults))
    }

    /// The Settings toggle stores "on"/"off" under `defaultsKey`; both round-trip through resolve.
    @Test func toggleWrittenValuesRoundTrip() {
        let defaults = scratchDefaults()
        defaults.set("on", forKey: Setting.defaultsKey)
        #expect(Setting.resolve(environment: [:], defaults: defaults))
        defaults.set("off", forKey: Setting.defaultsKey)
        #expect(Setting.resolve(environment: [:], defaults: defaults) == false)
        #expect(Setting.defaultsKey == "nucleic.runtime.stepBoundaries")
        #expect(Setting.envKey == "NUCLEIC_STEP_BOUNDARIES")
    }

    @Test func explicitConfigurationInjectionStillWins() {
        #expect(ClaudeCodeBackend.Configuration(stepBoundaries: true).stepBoundaries)
        #expect(ClaudeCodeBackend.Configuration(stepBoundaries: false).stepBoundaries == false)
        #expect(CodexAppServerBackend.Configuration(stepBoundaries: true).stepBoundaries)
    }
}
