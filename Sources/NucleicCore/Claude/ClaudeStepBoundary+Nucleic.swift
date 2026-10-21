import Foundation
import HydrangeaPluginClaude

/// Nucleic's wording for the Claude plugin's step-boundary `defer` (platform plan A2 P9d). The plugin's
/// `ClaudeStepBoundary.HookAnswer.wireJSON(deferReason:)` takes the reason as host data; this thin
/// adapter keeps the pre-move `wireJSON()` the control server's route answers with, so its bytes are
/// unchanged.
extension ClaudeStepBoundary {
    /// The `permissionDecisionReason` of Nucleic's `defer` answer.
    public static let nucleicDeferReason =
        "Nucleic paused this session at a step boundary to move it."
}

extension ClaudeStepBoundary.HookAnswer {
    /// ``wireJSON(deferReason:)`` with Nucleic's wording.
    public func wireJSON() -> String {
        wireJSON(deferReason: ClaudeStepBoundary.nucleicDeferReason)
    }
}
