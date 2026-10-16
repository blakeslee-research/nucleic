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

        /// Sources that read through a credential port: the Grok subscription's access token as
        /// `.grokAuth` and the user's stored API keys as `.xaiAPIKey` / `.openAIAPIKey`. No refresh
        /// token and no ChatGPT OAuth token is reachable through a port, so none can be returned.
        /// A Codex CLI API-key login has no read-only API either, so that tier stays unavailable.
        public static func port(
            _ credentials: any HydrangeaCredentialPort,
            environment: @escaping @Sendable (_ name: String) -> String? = {
                ProcessInfo.processInfo.environment[$0]
            }
        ) -> Sources {
            Sources(
                grokSubscriptionToken: { await credentials.freshAccessToken(.grokAuth) },
                codexAuthFileAPIKey: { nil },
                xAIControlAPIKey: { await credentials.secret(.xaiAPIKey) },
                openAIControlAPIKey: { await credentials.secret(.openAIAPIKey) },
                environment: environment)
        }
        // The host's own sources (`Sources.live`) are declared host-side, beside its credential
        // port, so this directory names no host type (A2 P9d moves it into the Claude plugin).
    }

    /// Returns non-empty, de-duplicated credentials in provider precedence order.
    public static func resolve(
        provider: TranslationTarget.Provider,
        sources: Sources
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
