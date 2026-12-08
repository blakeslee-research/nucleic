import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaNode

/// The lease drills (C5 P9; hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §8.15): four scenarios of
/// the shared drill format, replayed on the lease fake mesh by `HydrangeaLeaseDrillRunner`. They
/// live in the corpus beside the others, but are not in `HydrangeaDrillScenarioLibrary.names`:
/// the node runner has no leases to play them on.
@Suite("Lease drills", .serialized, .timeLimit(.minutes(5)))
struct HydrangeaLeaseDrillTests {
    private typealias Library = HydrangeaDrillScenarioLibrary

    @Test(arguments: HydrangeaLeaseDrillLibrary.names)
    func theScenarioFileIsPinned(name: String) throws {
        let (file, canonical, scenario) = try Library.pin(Library.url(name))
        #expect(canonical == file)
        #expect(scenario.name == name)
        // Every lease outcome is the lease runner's own capability; safety stays on the model's.
        #expect(scenario.expectations.safety.allSatisfy { ($0.requires ?? []).isEmpty })
        #expect(scenario.expectations.liveness.allSatisfy {
            $0.requires == [HydrangeaLeaseDrillRunner.capability]
        })
    }

}
