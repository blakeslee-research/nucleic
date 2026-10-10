import Foundation
import NucleicCore
import HydrangeaProtocol
import Testing

@testable import NucleicApp

struct ComposerModelOverrideTests {
    @Test func parsesHyphenatedModelAndEffortFromSuffix() {
        let text = "/override:gpt-6.1-sol-high Fix the flaky test"
        let parsed = ComposerModelOverride.parse(in: text)

        #expect(parsed?.selection.model == "gpt-6.1-sol")
        #expect(parsed?.selection.effort == "high")
        #expect(parsed?.promptText(in: text) == "Fix the flaky test")
    }

    @Test func acceptsDirectiveAfterPromptAndRemovesAdjacentSpace() {
        let text = "Fix the flaky test /override:claude-sonnet-4-6-extra"
        let parsed = ComposerModelOverride.parse(in: text)

        #expect(parsed?.selection.model == "claude-sonnet-4-6")
        #expect(parsed?.selection.effort == "xhigh")
        #expect(parsed?.promptText(in: text) == "Fix the flaky test")
    }

    @Test func rejectsUnknownModelsUnsupportedEffortsAndEmbeddedTokens() {
        #expect(ComposerModelOverride.parse(in: "/override:gpt-imaginary-high hello") == nil)
        #expect(ComposerModelOverride.parse(in: "/override:gpt-5.4-ultra hello") == nil)
        #expect(ComposerModelOverride.parse(in: "word/override:gpt-5.4-high hello") == nil)
    }

    @Test func proAliasRequiresProCatalogAccess() {
        let text = "/override:gpt-6.1-sol-pro hello"
        #expect(ComposerModelOverride.parse(in: text, codexPro: false) == nil)
        #expect(ComposerModelOverride.parse(in: text, codexPro: true)?.selection.effort == "ultra")
    }

    /// GPT-6 Astra graduated out of `overrideOnlyModels` when the routing matrix scored it, so
    /// it now has to be reachable *both* ways: by typing the directive, and from every list a
    /// user or the router picks from.
    @Test func reachesGPT6AstraByDirectiveAndFromEveryList() {
        let text = "/override:gpt-6-astra-max Port the parser"
        let parsed = ComposerModelOverride.parse(in: text)

        #expect(parsed?.selection.model == "gpt-6-astra")
        #expect(parsed?.selection.effort == "max")
        #expect(parsed?.promptText(in: text) == "Port the parser")

        // Listed everywhere a selection can be made without typing it.
        #expect(ModelCatalog.models.contains("gpt-6-astra"))
        #expect(ModelCatalog.modelGroups.flatMap { $0 }.contains("gpt-6-astra"))
        #expect(ModelCatalog.models(for: .codex).contains("gpt-6-astra"))
        #expect(ModelCatalog.supervisorChoices.contains { $0.model == "gpt-6-astra" })
        #expect(ModelCatalog.wireCatalog(codexPro: true).allModels.contains { $0.sku == "gpt-6-astra" })
    }

    /// The seam itself still has to hold: `overrideOnlyModels` is empty today, and an empty list
    /// must leave `/override:` naming exactly the picker's models and nothing more — otherwise
    /// the next uncharacterized SKU parked there would be either unreachable or already listed.
    @Test func emptyOverrideOnlyListLeavesTheDirectiveOnThePickerModels() {
        #expect(ModelCatalog.overrideOnlyModels.isEmpty)
        #expect(ModelCatalog.overrideModels == ModelCatalog.models)
        for backend in [BackendID.claudeCode, .codex, .grok] {
            #expect(ModelCatalog.overrideModels(for: backend) == ModelCatalog.models(for: backend))
        }
    }

    /// Astra is fully described, the way any routable model has to be: it runs on Codex, renders
    /// a real name, reports a real window, and carries its own ladder.
    @Test func describesGPT6AstraLikeEveryOtherRoutedModel() {
        #expect(BackendID.forModel("gpt-6-astra") == .codex)
        #expect(ModelCatalog.displayName("gpt-6-astra") == "GPT-6 Astra")
        #expect(ModelCatalog.effortNoun(for: "gpt-6-astra") == "Reasoning")
        #expect(ModelCatalog.contextWindow(for: "gpt-6-astra") == 350_000)
        #expect(ModelCatalog.efforts(for: "gpt-6-astra").last == "max")
        // Codex-branded Pro mode is Sol's alone; Astra tops out at max.
        #expect(!ModelCatalog.efforts(for: "gpt-6-astra", codexPro: true).contains(ModelCatalog.proEffort))
        #expect(ComposerModelOverride.parse(in: "/override:gpt-6-astra-pro hi", codexPro: true) == nil)
    }

    /// In an existing chat the directive is scoped to the session's backend, so Astra is offered
    /// to a Codex chat and withheld from a Grok one — matching the picker's rule.
    @Test func scopesAstraToItsOwnBackendInSession() {
        #expect(ModelCatalog.overrideModels(for: .codex).contains("gpt-6-astra"))
        #expect(!ModelCatalog.overrideModels(for: .grok).contains("gpt-6-astra"))

        let text = "/override:gpt-6-astra-high hi"
        #expect(
            ComposerModelOverride.parse(
                in: text, allowedModels: ModelCatalog.overrideModels(for: .codex))?
                .selection.model == "gpt-6-astra")
        #expect(
            ComposerModelOverride.parse(
                in: text, allowedModels: ModelCatalog.overrideModels(for: .grok)) == nil)
    }

    @Test @MainActor func cacheInvalidatesForTextCatalogAndEntitlementChanges() {
        let cache = ComposerModelOverrideCache()
        let ordinary = "/override:gpt-6.1-sol-high hello"
        let pro = "/override:gpt-6.1-sol-pro hello"

        #expect(cache.value(in: ordinary)?.selection.model == "gpt-6.1-sol")
        #expect(cache.value(in: ordinary, allowedModels: ["claude-sonnet-4-6"]) == nil)
        #expect(cache.value(in: pro, codexPro: false) == nil)
        #expect(cache.value(in: pro, codexPro: true)?.selection.effort == "ultra")
    }
}
