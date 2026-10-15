import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaRuntime

/// One row of ``RiskVerdictGolden``: a tool call and the verdicts the pre-move classifier gave it.
struct RiskVerdictRow: Decodable {
    let tool: String
    let input: String
    let risk: String
    let title: String
    let detail: String
    let edited: [String]
    let referenced: [String]

    var inputValue: JSONValue {
        get throws { try JSONDecoder().decode(JSONValue.self, from: Data(input.utf8)) }
    }

    static func parse(_ lines: String) throws -> [RiskVerdictRow] {
        try lines.split(separator: "\n").map {
            try JSONDecoder().decode(RiskVerdictRow.self, from: Data($0.utf8))
        }
    }
}

@Suite struct GenericRiskClassifierTests {
    /// The policy split moved the classifier into the SDK without changing a single verdict: every
    /// row of the corpus pinned before the move classifies, titles and details the same, with the
    /// host's fallbacks (the tool name for a title, the pretty input for a detail) applied.
    @Test func verdictsMatchThePreMoveGolden() throws {
        let rows = try RiskVerdictRow.parse(RiskVerdictGolden.lines)
        #expect(rows.count == 554)
        var mismatches: [String] = []
        for row in rows {
            let input = try row.inputValue
            let risk = GenericRiskClassifier.classify(toolName: row.tool, input: input)
            let title = GenericRiskClassifier.title(toolName: row.tool, input: input) ?? row.tool
            let detail = GenericRiskClassifier.detail(toolName: row.tool, input: input)
                ?? GenericRiskClassifier.fallbackDetail(input)
            let edited = GenericRiskClassifier.editedPaths(toolName: row.tool, input: input)
            let referenced = GenericRiskClassifier.referencedPaths(toolName: row.tool, input: input)
            if risk.rawValue != row.risk || title != row.title || detail != row.detail
                || edited != row.edited || referenced != row.referenced
            {
                mismatches.append("\(row.tool) \(row.input)")
            }
        }
        #expect(mismatches.isEmpty, "\(mismatches.count) verdicts changed: \(mismatches.prefix(5))")
    }

    /// The built-in rows win over a host table, so a host cannot relabel `Bash`; a name only the
    /// table knows takes the table's rule; anything else is unknown.
    @Test func hostTableComposesBehindTheBuiltIns() {
        let table = ToolRiskTable([
            "Bash": { _ in .readOnly },
            "host_tool": { input in input["force"]?.boolValue == true ? .destructive : .write },
        ])
        #expect(
            GenericRiskClassifier.classify(
                toolName: "Bash", input: ["command": "rm -rf /tmp/x"], table: table) == .destructive)
        #expect(GenericRiskClassifier.classify(toolName: "host_tool", input: [:], table: table) == .write)
        #expect(
            GenericRiskClassifier.classify(toolName: "host_tool", input: ["force": true], table: table)
                == .destructive)
        #expect(GenericRiskClassifier.classify(toolName: "host_tool", input: [:]) == .unknown)
        #expect(GenericRiskClassifier.risk(toolName: "host_tool", input: [:]) == nil)
    }

    @Test func fixedRiskTableAndMerging() {
        let read = ToolRiskTable(["a", "b"], risk: .readOnly)
        let write = ToolRiskTable(["b", "c"], risk: .write)
        let merged = read.merging(write)
        #expect(merged.toolNames == ["a", "b", "c"])
        #expect(merged.risk(toolName: "b", input: [:]) == .readOnly)
        #expect(merged.risk(toolName: "c", input: [:]) == .write)
        #expect(merged.risk(toolName: "d", input: [:]) == nil)
    }

    /// A recognized tool missing its key argument is not titled or detailed here, so the host's
    /// fallbacks apply exactly as the pre-move classifier's fall-through did.
    @Test func recognizedToolWithoutItsArgumentDefersToTheHost() {
        #expect(GenericRiskClassifier.title(toolName: "Bash", input: [:]) == nil)
        #expect(GenericRiskClassifier.detail(toolName: "Edit", input: ["x": 1]) == nil)
        #expect(GenericRiskClassifier.fallbackDetail([:]) == "")
        #expect(GenericRiskClassifier.fallbackDetail(.null) == "")
        #expect(GenericRiskClassifier.title(toolName: "ToolSearch", input: [:]) == "Find tools")
    }
}
