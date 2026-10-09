import Foundation
import HydrangeaProtocol

/// The foreign provider selected when a GPT- or Grok-family SKU is run by the Claude harness.
public struct TranslationTarget: Sendable, Hashable {
    public enum Provider: String, Sendable {
        case openAI
        case xAI
    }

    public typealias Environment = (_ name: String) -> String?

    public let provider: Provider
    public let baseURL: URL
    public let requestedSKU: String
    public let upstreamModelID: String
    public let backgroundModelID: String

    public init(
        provider: Provider,
        baseURL: URL,
        requestedSKU: String,
        upstreamModelID: String,
        backgroundModelID: String
    ) {
        self.provider = provider
        self.baseURL = baseURL
        self.requestedSKU = requestedSKU
        self.upstreamModelID = upstreamModelID
        self.backgroundModelID = backgroundModelID
    }

    /// Resolves catalog SKUs without consulting mutable application state. The environment reader
    /// is injectable because Swift Testing executes suites concurrently in one process.
    public static func forSKU(
        _ sku: String?,
        environment: Environment = { ProcessInfo.processInfo.environment[$0] }
    ) -> TranslationTarget? {
        guard let sku, !sku.isEmpty else { return nil }

        let provider: Provider
        let defaultBaseURL: URL
        let overrideName: String
        let backgroundModelID: String
        switch BackendID.forModel(sku) {
        case .codex:
            provider = .openAI
            defaultBaseURL = URL(string: "https://api.openai.com")!
            overrideName = "NUCLEIC_TRANSLATION_OPENAI_UPSTREAM"
            backgroundModelID = "gpt-6-luna"
        case .grok:
            provider = .xAI
            defaultBaseURL = URL(string: "https://api.x.ai")!
            overrideName = "NUCLEIC_TRANSLATION_XAI_UPSTREAM"
            backgroundModelID = "grok-4.3"
        default:
            return nil
        }

        let override = environment(overrideName)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let baseURL = override.flatMap { $0.isEmpty ? nil : URL(string: $0) } ?? defaultBaseURL
        let aliases = [
            // Catalog-friendly name; xAI currently accepts this stable coding-model alias.
            "grok-build": "grok-code-fast-1",
        ]
        return TranslationTarget(
            provider: provider,
            baseURL: baseURL,
            requestedSKU: sku,
            upstreamModelID: aliases[sku] ?? sku,
            backgroundModelID: backgroundModelID)
    }
}
