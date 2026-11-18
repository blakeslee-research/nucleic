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

    /// No supervisor configured (or one outside the catalog) takes nothing away — the filter is
    /// scoped to the reservation, not a general blocklist.
    @Test func noSupervisorLeavesTheCatalogIntact() {
        #expect(ModelCatalog.orchestraWorkerGroups(supervisor: nil) == ModelCatalog.modelGroups)
        #expect(
            ModelCatalog.orchestraWorkerGroups(supervisor: "not-a-catalog-model")
                == ModelCatalog.modelGroups)
    }

    /// The picker's `selection` must always name a row that exists. A stored pin equal to the
    /// current supervisor — the user switched supervisors, or an older build wrote it — reads back
    /// as Intelligent, which is also what the core does with it.
    @Test func aStoredPinThatCollidesWithTheSupervisorReadsAsIntelligent() {
        for supervisor in supervisorModels {
            #expect(
                ModelCatalog.orchestraWorkerModel(stored: supervisor, supervisor: supervisor)
                    == ModelCatalog.intelligentWorkerModel)
            // Everything still on the menu survives the round trip untouched.
            for sku in ModelCatalog.orchestraWorkerGroups(supervisor: supervisor).flatMap({ $0 }) {
                #expect(ModelCatalog.orchestraWorkerModel(stored: sku, supervisor: supervisor) == sku)
            }
            #expect(
                ModelCatalog.orchestraWorkerModel(
                    stored: ModelCatalog.intelligentWorkerModel, supervisor: supervisor)
                    == ModelCatalog.intelligentWorkerModel)
        }
    }

    /// Whatever the defaults hold, what the app pushes into the store at launch is a value the
    /// picker can display and the spawn path will honor.
    @Test func theLaunchValueIsAlwaysOnTheMenu() {
        let supervisor = ModelCatalog.storedSupervisorChoice.model
        let choice = ModelCatalog.storedOrchestraWorkerChoice
        #expect(choice != supervisor)
        let offered =
            ModelCatalog.orchestraWorkerGroups(supervisor: supervisor).flatMap { $0 }
            + [ModelCatalog.intelligentWorkerModel]
        #expect(offered.contains(choice))
    }
}
