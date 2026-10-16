import Foundation
import Testing

@testable import NucleicCore

/// The app's half of B5's root lanes and implicit locks: the two settings the convergence
/// delegate answers the node with.
@Suite("Project convergence settings")
@MainActor
struct ProjectConvergenceTests {
    private func scratchDefaults() -> UserDefaults {
        let name = "nucleic.tests.convergence.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test("root lanes are on and implicit locks off until a setting says otherwise")
    func defaults() {
        let defaults = scratchDefaults()
        #expect(AppStore.convergenceFlag(AppStore.rootLanesDefaultsKey, default: true, defaults: defaults))
        #expect(!AppStore.convergenceFlag(AppStore.implicitLocksDefaultsKey, default: false, defaults: defaults))
    }

    @Test("a stored value wins over the default, both ways")
    func storedValuesWin() {
        let defaults = scratchDefaults()
        defaults.set(false, forKey: AppStore.rootLanesDefaultsKey)
        defaults.set(true, forKey: AppStore.implicitLocksDefaultsKey)
        #expect(!AppStore.convergenceFlag(AppStore.rootLanesDefaultsKey, default: true, defaults: defaults))
        #expect(AppStore.convergenceFlag(AppStore.implicitLocksDefaultsKey, default: false, defaults: defaults))
    }

    @Test("the setting keys are the ones the plan names")
    func keys() {
        #expect(AppStore.rootLanesDefaultsKey == "nucleic.convergence.rootLanes")
        #expect(AppStore.implicitLocksDefaultsKey == "nucleic.convergence.implicitLocks")
    }
}
