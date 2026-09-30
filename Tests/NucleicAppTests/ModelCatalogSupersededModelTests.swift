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

    @Test func remapIsIdempotentAndLeavesLiveSKUsAlone() {
        for sku in ModelCatalog.models {
            #expect(ModelCatalog.currentModel(sku) == sku)
        }
        for retired in ModelCatalog.supersededModels.keys {
            let once = ModelCatalog.currentModel(retired)
            #expect(ModelCatalog.currentModel(once) == once)
        }
        // An unknown SKU is passed through rather than rewritten, so a build that doesn't know
        // a model yet still round-trips whatever a newer one stored.
        #expect(ModelCatalog.currentModel("some-future-model") == "some-future-model")
    }

    /// A rename may not move a stored setting onto another provider. The rest of the remap's
    /// intent — same lane, same price point — is documented on `supersededModels` itself; Terra
    /// is the one entry that isn't like-for-like, since GPT-6 folded the mid tier into Sol.
    @Test func generationalRenamesStayOnTheirProvider() {
        for (retired, successor) in ModelCatalog.supersededModels {
            #expect(
                BackendID.forModel(retired) == BackendID.forModel(successor),
                "\(retired) → \(successor) crosses providers")
        }
    }

    /// The specific migrations this lineup owes its users, named rather than derived, so
    /// dropping one from the map is a test failure instead of a silent reset.
    @Test func storedPredecessorsLandOnTheirNamedSuccessors() {
        #expect(ModelCatalog.currentModel("claude-opus-5") == "claude-opus-5-5")
        #expect(ModelCatalog.currentModel("claude-sonnet-5") == "claude-sonnet-5-5")
        #expect(ModelCatalog.currentModel("claude-fable-5") == "claude-fable-5-1")
        #expect(ModelCatalog.currentModel("gpt-5.6-sol") == "gpt-6.1-sol")
        #expect(ModelCatalog.currentModel("gpt-6-sol") == "gpt-6.1-sol")
        #expect(ModelCatalog.currentModel("gpt-5.6-luna") == "gpt-6-luna")
        #expect(ModelCatalog.currentModel("gpt-5.6-terra") == "gpt-6.1-sol")
        #expect(ModelCatalog.currentModel("grok-4.5") == "grok-4.7")
    }
}
