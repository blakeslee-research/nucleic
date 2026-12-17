import Foundation
import Testing

@testable import HydrangeaProtocol

/// The remote composer's `/override:` directive. It must accept exactly what the Mac accepts for
/// the models the phone knows about, and leave everything else as ordinary prompt text.
@Suite struct ComposerOverrideDirectiveTests {
    private static let models: [(sku: String, efforts: [String])] = [
        ("claude-opus-5-5", ["low", "medium", "high", "xhigh", "max"]),
        ("claude-opus-5-5[1m]", ["low", "medium", "high", "max"]),
        ("gpt-6.1-sol", ["low", "medium", "high", "xhigh", "ultra"]),
        ("gpt-6", ["low", "high"]),
    ]

    private func parse(_ text: String) -> ComposerOverrideDirective? {
        ComposerOverrideDirective.parse(in: text, models: Self.models)
    }

    @Test func parsesAModelWithHyphensAndAnEffort() throws {
        let directive = try #require(parse("/override:claude-opus-5-5-high fix the bug"))
        #expect(directive.model == "claude-opus-5-5")
        #expect(directive.effort == "high")
    }

    @Test func prefersTheLongestMatchingSKU() throws {
        // `gpt-6` is a prefix of `gpt-6.1-sol`; the longer SKU must win.
        let directive = try #require(parse("/override:gpt-6.1-sol-high"))
        #expect(directive.model == "gpt-6.1-sol")
    }

    @Test func isCaseInsensitiveAndCanonicalizesFriendlyEfforts() throws {
        let extra = try #require(parse("/OVERRIDE:Claude-Opus-5-5-Extra"))
        #expect(extra.model == "claude-opus-5-5")
        #expect(extra.effort == "xhigh")
        let pro = try #require(parse("/override:gpt-6.1-sol-pro"))
        #expect(pro.effort == "ultra")
    }

    @Test func rejectsAnEffortTheModelDoesNotSupport() {
        #expect(parse("/override:gpt-6-max") == nil)
        #expect(parse("/override:claude-opus-5-5[1m]-xhigh") == nil)
    }

    @Test func rejectsUnknownModelsAndMidWordTokens() {
        #expect(parse("/override:claude-sonnet-9-high") == nil)
        #expect(parse("see path/override:claude-opus-5-5-high") == nil)
        #expect(parse("/override:") == nil)
        #expect(parse("no directive here") == nil)
    }

    @Test func findsADirectiveAfterAnInvalidOne() throws {
        let directive = try #require(parse("/override:nope-high /override:gpt-6-low go"))
        #expect(directive.model == "gpt-6")
        #expect(directive.effort == "low")
    }

    @Test func promptTextRemovesTheTokenAndOneAdjacentSpace() throws {
        let leading = "/override:gpt-6-low  fix it"
        #expect(try #require(parse(leading)).promptText(in: leading) == "fix it")
        let inline = "fix /override:gpt-6-low the bug"
        #expect(try #require(parse(inline)).promptText(in: inline) == "fix the bug")
        let trailing = "fix the bug /override:gpt-6-low"
        #expect(try #require(parse(trailing)).promptText(in: trailing) == "fix the bug")
        let alone = "/override:gpt-6-low"
        #expect(try #require(parse(alone)).promptText(in: alone) == "")
    }

    @Test func catalogParseCanBeLimitedToOneBackend() {
        let catalog = WireModelCatalog(
            groups: [
                [WireModelCatalog.Model(
                    sku: "claude-opus-5-5", displayName: "Opus 5.5", backend: .claudeCode,
                    contextBadge: nil, contextWindow: 1_000_000,
                    efforts: ["low", "high", "max"], effortNoun: "Effort")],
                [WireModelCatalog.Model(
                    sku: "gpt-6", displayName: "GPT-6", backend: .codex,
                    contextBadge: nil, contextWindow: 400_000,
                    efforts: ["low", "high"], effortNoun: "Reasoning")],
            ],
            effortDisplayNames: [:], orchestraSentinel: "orchestra",
            orchestraRequiresControlNote: "", fallbackModel: "claude-opus-5-5",
            fallbackEffort: "high")
        let text = "/override:gpt-6-high"
        #expect(ComposerOverrideDirective.parse(in: text, catalog: catalog)?.model == "gpt-6")
        #expect(ComposerOverrideDirective.parse(in: text, catalog: catalog, backend: .claudeCode) == nil)
    }
}
