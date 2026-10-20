import Foundation
import HydrangeaProtocol

enum TranslationEffort {
    static let supported = Set(["none", "low", "medium", "high", "xhigh", "max"])

    static func openAI(from request: AnthropicMessagesRequest) -> String? {
        if let effort = request.outputConfig?["effort"]?.stringValue?.lowercased(),
            supported.contains(effort) || effort == "ultra"
        {
            return effort == "ultra" ? "max" : effort
        }
        guard let thinking = request.thinking,
            let type = thinking["type"]?.stringValue
        else { return nil }
        if type == "enabled", let budget = thinking["budget_tokens"]?.intValue {
            return effort(forBudget: budget)
        }
        if type == "adaptive" { return "medium" }
        return nil
    }

    static func effort(forBudget budget: Int) -> String {
        if budget < 4_000 { return "low" }
        if budget < 16_000 { return "medium" }
        return "high"
    }
}
