import Foundation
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
}
