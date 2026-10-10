import Foundation

public enum ApprovalPolicy: Sendable {
    case interactive
    /// Non-interactive backends (Codex exec) or unattended runs: a fixed rule set,
    /// fail-closed for anything unmatched (BACKEND_PROTOCOL §4.2).
    case fixed(rules: [FixedRule])

    public struct FixedRule: Sendable {
        public enum Effect: Sendable { case allow, deny }
        public let toolName: String
        public let pattern: String?
        public let effect: Effect

        public init(toolName: String, pattern: String? = nil, effect: Effect) {
            self.toolName = toolName
            self.pattern = pattern
            self.effect = effect
        }
    }
}
