import Foundation
import Testing

@testable import HydrangeaNode
@testable import NucleicCore

/// The "Automatic evacuation" setting (platform plan B3): off by default, persisted in
/// UserDefaults, and the one input to `Configuration.evacuation.auto` at node construction.
@Suite("Evacuation policy setting")
@MainActor
struct EvacuationPolicySettingTests {
    private func scratchDefaults() -> UserDefaults {
        let name = "EvacuationPolicySettingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func theSettingFlowsIntoThePolicyAndOnlyChangesAuto() {
        let defaults = scratchDefaults()
        defaults.set(true, forKey: AppStore.automaticEvacuationDefaultsKey)
        let policy = AppStore.hydrangeaEvacuationPolicy(defaults: defaults)
        #expect(policy.auto)
        var expected = HydrangeaEvacuationPolicy()
        expected.auto = true
        #expect(policy == expected)

        defaults.set(false, forKey: AppStore.automaticEvacuationDefaultsKey)
        #expect(!AppStore.hydrangeaEvacuationPolicy(defaults: defaults).auto)
    }

}
