import Foundation
import NucleicCore
import NucleicProtocol
import Testing

@testable import NucleicApp

struct ComposerModelOverrideTests {
    @Test func parsesHyphenatedModelAndEffortFromSuffix() {
        let text = "/override:gpt-5.6-sol-high Fix the flaky test"
        let parsed = ComposerModelOverride.parse(in: text)

        #expect(parsed?.selection.model == "gpt-5.6-sol")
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
        let text = "/override:gpt-5.6-sol-pro hello"
        #expect(ComposerModelOverride.parse(in: text, codexPro: false) == nil)
        #expect(ComposerModelOverride.parse(in: text, codexPro: true)?.selection.effort == "ultra")
    }

    /// GPT-6 Astra is reachable *only* through the directive: the whole point of
    /// `overrideOnlyModels` is that it is absent from every list a user or the router picks from.
    @Test func reachesUnlistedGPT6AstraThroughTheDirectiveOnly() {
        let text = "/override:gpt-6-astra-max Port the parser"
        let parsed = ComposerModelOverride.parse(in: text)

        #expect(parsed?.selection.model == "gpt-6-astra")
        #expect(parsed?.selection.effort == "max")
        #expect(parsed?.promptText(in: text) == "Port the parser")

        // Not offered anywhere a selection can be made without typing it.
        #expect(!ModelCatalog.models.contains("gpt-6-astra"))
        #expect(!ModelCatalog.modelGroups.flatMap { $0 }.contains("gpt-6-astra"))
        #expect(!ModelCatalog.models(for: .codex).contains("gpt-6-astra"))
        #expect(!ModelCatalog.supervisorChoices.contains { $0.model == "gpt-6-astra" })
        #expect(!ModelCatalog.wireCatalog(codexPro: true).allModels.contains { $0.sku == "gpt-6-astra" })
    }

    /// The unlisted SKU still has to be a fully described model, because a chat started on it is
    /// an ordinary chat: it runs on Codex, renders a real name, and reports a real window.
    @Test func describesUnlistedGPT6AstraLikeAListedModel() {
        #expect(BackendID.forModel("gpt-6-astra") == .codex)
        #expect(ModelCatalog.displayName("gpt-6-astra") == "GPT-6 Astra")
        #expect(ModelCatalog.effortNoun(for: "gpt-6-astra") == "Reasoning")
        #expect(ModelCatalog.contextWindow(for: "gpt-6-astra") == 350_000)
        #expect(ModelCatalog.efforts(for: "gpt-6-astra").last == "max")
        // Codex-branded Pro mode is Sol's alone; Astra tops out at max.
        #expect(!ModelCatalog.efforts(for: "gpt-6-astra", codexPro: true).contains(ModelCatalog.proEffort))
        #expect(ComposerModelOverride.parse(in: "/override:gpt-6-astra-pro hi", codexPro: true) == nil)
    }

    /// In an existing chat the directive is scoped to the session's backend, so the unlisted SKU
    /// is offered to a Codex chat and withheld from a Claude one — matching the picker's rule.
    @Test func scopesTheUnlistedSKUToItsOwnBackendInSession() {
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
        let ordinary = "/override:gpt-5.6-sol-high hello"
        let pro = "/override:gpt-5.6-sol-pro hello"

        #expect(cache.value(in: ordinary)?.selection.model == "gpt-5.6-sol")
        #expect(cache.value(in: ordinary, allowedModels: ["claude-sonnet-4-6"]) == nil)
        #expect(cache.value(in: pro, codexPro: false) == nil)
        #expect(cache.value(in: pro, codexPro: true)?.selection.effort == "ultra")
    }
}
