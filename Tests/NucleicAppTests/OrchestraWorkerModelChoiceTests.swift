import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

/// Settings' Orchestra rows must not offer a worker pin the spawn path would refuse. The
/// supervisor's own SKU is reserved for the supervisor (`AppStore.orchestraReservedWorkerModel`), so
/// the Worker model picker drops it and a stored value that has since collided with the supervisor
/// reads as Intelligent rather than as a choice that silently doesn't apply.
@Suite("Orchestra worker model choice")
struct OrchestraWorkerModelChoiceTests {
    /// One entry per distinct supervisor SKU — `supervisorChoices` lists each model once per level
    /// (Balanced, Deep, Max), and the reservation is about the model, not the effort.
    private var supervisorModels: [String] {
        var seen = Set<String>()
        return ModelCatalog.supervisorChoices.map(\.model).filter { seen.insert($0).inserted }
    }

    @Test func pickerNeverOffersTheSupervisorsOwnModel() {
        for supervisor in supervisorModels {
            let groups = ModelCatalog.orchestraWorkerGroups(supervisor: supervisor)
            #expect(
                !groups.flatMap { $0 }.contains(supervisor),
                "\(supervisor) is conducting and must not be offered as a worker pin")
            // Only that one SKU goes: every other model the composer offers is still pinnable.
            let expected = ModelCatalog.modelGroups.flatMap { $0 }.filter { $0 != supervisor }
            #expect(groups.flatMap { $0 } == expected)
            #expect(!groups.contains { $0.isEmpty }, "an emptied provider group would draw a bare divider")
        }
    }

}
