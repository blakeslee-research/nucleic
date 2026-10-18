import Foundation

/// Nucleic's spellings for the token proxy and the translation lanes (A2 P10). The proxy and
/// `Translation/` are otherwise app-type-free and are headed for the Claude plugin (P11 notes), whose
/// purity gate forbids the brand word, so the strings live here and reach them as data.

extension TranslationTarget.UpstreamOverrideKeys {
    /// The environment variables that point a translation lane at another upstream (tests, staging).
    static let nucleic = TranslationTarget.UpstreamOverrideKeys(
        openAI: "NUCLEIC_TRANSLATION_OPENAI_UPSTREAM",
        xAI: "NUCLEIC_TRANSLATION_XAI_UPSTREAM")
}

extension TranslationTarget {
    /// ``forSKU(_:overrideKeys:environment:)`` with Nucleic's override keys, read from the process
    /// environment unless a reader is injected.
    public static func forSKU(
        _ sku: String?,
        environment: Environment = { ProcessInfo.processInfo.environment[$0] }
    ) -> TranslationTarget? {
        forSKU(sku, overrideKeys: .nucleic, environment: environment)
    }
}

extension ClaudeTokenProxy {
    /// The label of the queue confining a streamed request body's upload pump.
    static let uploadPumpQueueLabel = "xyz.blakeslee.nucleic.claude-token-proxy.upload-pump"
}
