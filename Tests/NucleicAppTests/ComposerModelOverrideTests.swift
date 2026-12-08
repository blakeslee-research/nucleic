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

    @Test func rejectsUnknownModelsUnsupportedEffortsAndEmbeddedTokens() {
        #expect(ComposerModelOverride.parse(in: "/override:gpt-imaginary-high hello") == nil)
        #expect(ComposerModelOverride.parse(in: "/override:gpt-5.4-ultra hello") == nil)
        #expect(ComposerModelOverride.parse(in: "word/override:gpt-5.4-high hello") == nil)
    }

}
