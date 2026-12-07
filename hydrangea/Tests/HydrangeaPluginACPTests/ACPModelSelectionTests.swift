import Foundation
import Testing

import HydrangeaProtocol

@testable import HydrangeaPluginACP

/// Selecting a specific model and thinking level through an ACP agent's session config options —
/// how Nucleic runs `gemini-4-neon` at `high` on the unmodified `agy`, which documents a Model and a
/// Thinking-level picker and also lists combined slugs (`gemini-4-neon-high`) from `agy models`.
@Suite struct ACPModelSelectionTests {
    private static func option(
        id: String, category: String?, current: String, values: [String], grouped: Bool = false
    ) -> JSONValue {
        let entries: [JSONValue] = values.map { .object(["value": .string($0), "name": .string($0)]) }
        var fields: [String: JSONValue] = [
            "id": .string(id), "name": .string(id), "type": .string("select"),
            "currentValue": .string(current),
            "options": grouped
                ? .array([.object(["group": .string("g"), "name": .string("Gemini"), "options": .array(entries)])])
                : .array(entries),
        ]
        if let category { fields["category"] = .string(category) }
        return .object(fields)
    }

    private static let separatePickers: JSONValue = .array([
        option(id: "model", category: "model", current: "gemini-4-hydrogen",
               values: ["gemini-4-hydrogen", "gemini-4-neon", "gemini-4-carbon"]),
        option(id: "thinking_level", category: "thought_level", current: "medium",
               values: ["low", "medium", "high", "extra"]),
    ])

    @Test func separatePickersSelectTheModelThenTheLevel() throws {
        let model = try #require(
            ACPProtocol.modelOptionChoice(configOptions: Self.separatePickers, model: "gemini-4-neon", effort: "high"))
        #expect(model == .init(configId: "model", value: "gemini-4-neon", includesEffort: false, isCurrent: false))
        let level = try #require(ACPProtocol.thoughtLevelChoice(configOptions: Self.separatePickers, effort: "high"))
        #expect(level == .init(configId: "thinking_level", value: "high", includesEffort: true, isCurrent: false))
        // agy spells the top level "Extra"; Nucleic's ladder calls it xhigh.
        #expect(ACPProtocol.thoughtLevelChoice(configOptions: Self.separatePickers, effort: "xhigh")?.value == "extra")
        // Auto means "leave the agent's level alone".
        #expect(ACPProtocol.thoughtLevelChoice(configOptions: Self.separatePickers, effort: "auto") == nil)
    }

    @Test func combinedSlugsCarryTheEffortAndAreMatchedFirst() throws {
        let options: JSONValue = .array([
            Self.option(id: "model", category: "model", current: "gemini-4-neon-medium",
                        values: ["gemini-4-neon-low", "gemini-4-neon-medium", "gemini-4-neon-high", "Gemini-4-Neon-XHigh"],
                        grouped: true),
        ])
        let high = try #require(ACPProtocol.modelOptionChoice(configOptions: options, model: "gemini-4-neon", effort: "high"))
        #expect(high == .init(configId: "model", value: "gemini-4-neon-high", includesEffort: true, isCurrent: false))
        // The agent's own spelling goes back unchanged.
        #expect(ACPProtocol.modelOptionChoice(configOptions: options, model: "gemini-4-neon", effort: "xhigh")?.value
            == "Gemini-4-Neon-XHigh")
        let current = try #require(
            ACPProtocol.modelOptionChoice(configOptions: options, model: "gemini-4-neon", effort: "medium"))
        #expect(current.isCurrent)
    }

    @Test func noMatchLeavesTheAgentsChoiceAlone() {
        #expect(ACPProtocol.modelOptionChoice(configOptions: Self.separatePickers, model: "gemini-4-argon", effort: "high") == nil)
        #expect(ACPProtocol.modelOptionChoice(configOptions: nil, model: "gemini-4-neon", effort: "high") == nil)
        // A non-model option is never treated as the model picker.
        let modeOnly: JSONValue = .array([Self.option(id: "mode", category: "mode", current: "auto", values: ["gemini-4-neon"])])
        #expect(ACPProtocol.modelOptionChoice(configOptions: modeOnly, model: "gemini-4-neon", effort: nil) == nil)
    }

    @Test func setModelIsTheFallbackForAgentsWithoutConfigOptions() {
        let models: JSONValue = .object([
            "currentModelId": .string("gemini-4-hydrogen"),
            "availableModels": .array([
                .object(["modelId": .string("gemini-4-hydrogen"), "name": .string("Hydrogen")]),
                .object(["modelId": .string("gemini-4-neon-high"), "name": .string("Neon (High)")]),
                .object(["modelId": .string("gemini-4-neon"), "name": .string("Neon")]),
            ]),
        ])
        #expect(ACPProtocol.setModelChoice(models: models, model: "gemini-4-neon", effort: "high") == "gemini-4-neon-high")
        #expect(ACPProtocol.setModelChoice(models: models, model: "gemini-4-neon", effort: "low") == "gemini-4-neon")
        #expect(ACPProtocol.setModelChoice(models: models, model: "gemini-4-carbon", effort: "high") == nil)
    }

    @Test func setConfigOptionParamsNameTheSessionOptionAndValue() {
        let choice = ACPProtocol.ConfigChoice(configId: "model", value: "gemini-4-neon", includesEffort: false, isCurrent: false)
        #expect(ACPProtocol.setConfigOptionParams(sessionId: "s1", choice: choice) == .object([
            "sessionId": .string("s1"), "configId": .string("model"), "value": .string("gemini-4-neon"),
        ]))
    }

    @Test func onlyAntigravitySelectsModelsAndOnlyForGeminiSKUs() {
        #expect(ACPAgent.antigravity.modelSKUPrefix == "gemini-")
        #expect(!ACPAgent.antigravity.sku.hasPrefix("gemini-"))  // its own SKU keeps agy's default
        for agent in ACPAgent.all where agent.backend != .antigravity {
            #expect(agent.modelSKUPrefix == nil, "\(agent.backend)")
        }
    }
}
