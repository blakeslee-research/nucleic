import Foundation
import HydrangeaProtocol

/// The risks of a host's own tools, as data: tool name → rule. A host's
/// `HydrangeaApprovalPolicy` composes this with ``GenericRiskClassifier`` so the SDK never needs
/// to know the host's tool names. A rule may read the call's input (a delete that is permanent
/// only when `permanent` is set, say); most are fixed.
public struct ToolRiskTable: Sendable {
    public typealias Rule = @Sendable (JSONValue) -> Risk

    private let rules: [String: Rule]

    public init(_ rules: [String: Rule] = [:]) {
        self.rules = rules
    }

    /// A table giving every name in `names` the same fixed `risk`.
    public init(_ names: [String], risk: Risk) {
        self.init(Dictionary(names.map { ($0, { @Sendable (_: JSONValue) in risk }) }) { first, _ in first })
    }

    /// The risk the table assigns `toolName`, or nil when the table does not name it.
    public func risk(toolName: String, input: JSONValue) -> Risk? {
        rules[toolName].map { $0(input) }
    }

    /// The tool names this table classifies.
    public var toolNames: Set<String> { Set(rules.keys) }

    /// This table plus `other`'s rows; on a shared name this table's rule wins.
    public func merging(_ other: ToolRiskTable) -> ToolRiskTable {
        ToolRiskTable(rules.merging(other.rules) { mine, _ in mine })
    }
}
