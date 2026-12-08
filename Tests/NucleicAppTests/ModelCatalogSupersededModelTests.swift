import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

/// A stored model SKU outlives the lineup it was chosen from: project defaults, orchestra
/// supervisor and worker settings, and per-session pins all persist the string. When a
/// generation lands, `supersededModels` is what keeps those settings meaning something instead
/// of silently collapsing to `fallbackModel`.
@Suite("Superseded model remap")
struct ModelCatalogSupersededModelTests {
    @Test func everySupersededSKUPointsAtAModelTheCatalogStillOffers() {
        for (retired, successor) in ModelCatalog.supersededModels {
            #expect(
                ModelCatalog.models.contains(successor),
                "\(retired) maps to \(successor), which the picker no longer lists")
            #expect(
                !ModelCatalog.models.contains(retired),
                "\(retired) is still listed, so it is not superseded")
            #expect(
                ModelCatalog.supersededModels[successor] == nil,
                "\(successor) is itself superseded — the remap must not need two hops")
        }
    }

}
