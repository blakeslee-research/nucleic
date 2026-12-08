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

}
