import Foundation
import HydrangeaPluginGrok

/// Nucleic's spellings over the Grok plugin's `GrokHookConfig` (platform plan A2 P9b): the generated
/// files are `nucleic-<uuid>.py`/`.json`, `NUCLEIC_GROK_HOOK_CONFIG` names the config (the fake
/// `grok` the contract tests run reads it), and an unreachable bridge denies as Nucleic's.
extension GrokHookConfig.Naming {
    static let nucleic = GrokHookConfig.Naming(
        filePrefix: "nucleic", configEnvironmentKey: "NUCLEIC_GROK_HOOK_CONFIG",
        bridgeName: "Nucleic")
}

extension GrokHookConfig {
    public static func generate(
        inWorktree worktreePath: String, serverURL: String, token: String
    ) throws -> GrokHookConfig {
        try generate(inWorktree: worktreePath, serverURL: serverURL, token: token, naming: .nucleic)
    }
}
