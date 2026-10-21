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

    /// The environment variables a host reads an upstream base-URL override from, one per provider.
    /// Host data (A2 P10): the host's spelling lives with the host (`TranslationHostSpellings`).
    public struct UpstreamOverrideKeys: Sendable, Hashable {
        public let openAI: String
        public let xAI: String

        public init(openAI: String, xAI: String) {
            self.openAI = openAI
            self.xAI = xAI
        }
    }

    /// Resolves a SKU to its lane under one host's override keys. The translating upstream re-resolves
    /// each request's own model through it, so the host's keys reach every lane (A2 P8).
    public typealias Resolver = @Sendable (_ sku: String?) -> TranslationTarget?

    /// A ``Resolver`` over `overrideKeys`, reading the process environment at each call unless a
    /// reader is injected.
    public static func resolver(
        overrideKeys: UpstreamOverrideKeys,
        environment: @escaping @Sendable (_ name: String) -> String? = {
            ProcessInfo.processInfo.environment[$0]
        }
    ) -> Resolver {
        { forSKU($0, overrideKeys: overrideKeys, environment: environment) }
    }

    /// Resolves catalog SKUs without consulting mutable application state. The environment reader
    /// is injectable because Swift Testing executes suites concurrently in one process.
    public static func forSKU(
        _ sku: String?,
        overrideKeys: UpstreamOverrideKeys,
        environment: Environment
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
            overrideName = overrideKeys.openAI
            backgroundModelID = "gpt-6-luna"
        case .grok:
            provider = .xAI
            defaultBaseURL = URL(string: "https://api.x.ai")!
            overrideName = overrideKeys.xAI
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
