import Foundation
import HydrangeaProtocol

/// Resolves foreign-provider inference credentials without ever exposing ChatGPT OAuth tokens.
public enum TranslationCredentials {
    /// Injectable credential sources keep resolution deterministic in the parallel Swift test suite.
    public struct Sources: Sendable {
        public var grokSubscriptionToken: @Sendable () async -> String?
        public var codexAuthFileAPIKey: @Sendable () async -> String?
        public var xAIControlAPIKey: @Sendable () async -> String?
        public var openAIControlAPIKey: @Sendable () async -> String?
        public var environment: @Sendable (_ name: String) -> String?

        public init(
            grokSubscriptionToken: @escaping @Sendable () async -> String?,
            codexAuthFileAPIKey: @escaping @Sendable () async -> String?,
            xAIControlAPIKey: @escaping @Sendable () async -> String?,
            openAIControlAPIKey: @escaping @Sendable () async -> String?,
            environment: @escaping @Sendable (_ name: String) -> String?
        ) {
            self.grokSubscriptionToken = grokSubscriptionToken
            self.codexAuthFileAPIKey = codexAuthFileAPIKey
            self.xAIControlAPIKey = xAIControlAPIKey
            self.openAIControlAPIKey = openAIControlAPIKey
            self.environment = environment
        }

        public static let live = Sources(
            grokSubscriptionToken: {
                // LOGIN SYNC's kill switch also forbids this read. GrokAuthFile performs a
                // read-only snapshot of the CLI-owned file; writers publish atomically under the
                // CLI's auth.json.lock, so readers never participate in the write flock.
                guard !GrokAuthFile.disabled,
                    let json = GrokAuthFile.hostLoginJSON(),
                    let entry = GrokCredentialFormat.reconciledEntry(json)
                else { return nil }
                return (entry["key"] as? String) ?? (entry["access_token"] as? String)
            },
            // CodexAuthFile intentionally exposes only ChatGPT subscription metadata and refresh
            // lineage. It has no read-only API for a Codex CLI API-key login, so this tier remains
            // unavailable rather than parsing or returning OAuth access/refresh tokens here.
            codexAuthFileAPIKey: { nil },
            xAIControlAPIKey: { XAIControlAPIKeyStore.load() },
            openAIControlAPIKey: { CodexControlAPIKeyStore.load() },
            environment: { ProcessInfo.processInfo.environment[$0] })
    }

    /// Returns non-empty, de-duplicated credentials in provider precedence order.
    public static func resolve(
        provider: TranslationTarget.Provider,
        sources: Sources = .live
    ) async -> [String] {
        let candidates: [String?]
        switch provider {
        case .xAI:
            candidates = [
                await sources.grokSubscriptionToken(),
                await sources.xAIControlAPIKey(),
                sources.environment("XAI_API_KEY"),
                sources.environment("GROK_CODE_XAI_API_KEY"),
            ]
        case .openAI:
            candidates = [
                await sources.codexAuthFileAPIKey(),
                await sources.openAIControlAPIKey(),
                sources.environment("OPENAI_API_KEY"),
            ]
        }

        var seen = Set<String>()
        return candidates.compactMap { candidate in
            guard let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                !trimmed.isEmpty, seen.insert(trimmed).inserted
            else { return nil }
            return trimmed
        }
    }
}
