import Foundation
import HydrangeaProtocol

/// Resolves the execution harness for a model without changing its provider identity.
public enum HarnessRouting {
    public static let gptViaClaudeEnvironmentKey = "NUCLEIC_HARNESS_GPT_VIA_CLAUDE"
    public static let grokViaClaudeEnvironmentKey = "NUCLEIC_HARNESS_GROK_VIA_CLAUDE"

    public static var gptViaClaudeEnabled: Bool {
        enabled(
            defaultsKey: ContainerServiceSettings.gptViaClaudeEnabledKey,
            environmentKey: gptViaClaudeEnvironmentKey,
            defaults: ContainerServiceSettings.defaults,
            environment: ProcessInfo.processInfo.environment)
    }

    public static var grokViaClaudeEnabled: Bool {
        enabled(
            defaultsKey: ContainerServiceSettings.grokViaClaudeEnabledKey,
            environmentKey: grokViaClaudeEnvironmentKey,
            defaults: ContainerServiceSettings.defaults,
            environment: ProcessInfo.processInfo.environment)
    }

    /// The backend that should execute `model`, after applying the Mac-local harness policy.
    /// Provider identity remains owned by ``BackendID/forModel(_:)``.
    public static func resolvedBackend(
        forModel model: String?,
        defaults: UserDefaults = ContainerServiceSettings.defaults,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> BackendID? {
        let providerBackend = BackendID.forModel(model)
        switch providerBackend {
        case .codex where enabled(
            defaultsKey: ContainerServiceSettings.gptViaClaudeEnabledKey,
            environmentKey: gptViaClaudeEnvironmentKey,
            defaults: defaults,
            environment: environment):
            return .claudeCode
        case .grok where enabled(
            defaultsKey: ContainerServiceSettings.grokViaClaudeEnabledKey,
            environmentKey: grokViaClaudeEnvironmentKey,
            defaults: defaults,
            environment: environment):
            return .claudeCode
        default:
            return providerBackend
        }
    }

    private static func enabled(
        defaultsKey: String,
        environmentKey: String,
        defaults: UserDefaults,
        environment: [String: String]
    ) -> Bool {
        if let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           let override = bool(from: raw) {
            return override
        }
        return defaults.bool(forKey: defaultsKey)
    }

    private static func bool(from raw: String) -> Bool? {
        switch raw.lowercased() {
        case "1", "true", "yes", "on": return true
        case "0", "false", "no", "off": return false
        default: return nil
        }
    }
}
