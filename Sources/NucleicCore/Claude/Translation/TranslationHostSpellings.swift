import Foundation
import HydrangeaPluginClaude

/// Nucleic's spellings for the token proxy and the translation lanes (A2 P8, P10). The proxy and the
/// translation engine live in the Claude plugin, whose purity gate forbids the brand word, so the
/// strings live here and reach them as data, and these overloads keep the app's call shapes.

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

    /// The resolver the app's lanes re-resolve each request's model through: Nucleic's override
    /// keys, read from the process environment at each call.
    static let nucleicResolver: Resolver = resolver(overrideKeys: .nucleic)
}

extension TranslatingUpstream {
    /// ``make(target:credentialPort:resolveTarget:)`` under Nucleic's override keys.
    public static func make(
        target: TranslationTarget, credentialPort: any HydrangeaCredentialPort
    ) -> ClaudeTokenProxy.Upstream {
        make(
            target: target, credentialPort: credentialPort,
            resolveTarget: TranslationTarget.nucleicResolver)
    }

    /// ``make(target:credentials:upstream:resolveTarget:)`` under Nucleic's override keys.
    public static func make(
        target: TranslationTarget,
        credentials: @escaping CredentialResolver,
        upstream: @escaping ProviderUpstream
    ) -> ClaudeTokenProxy.Upstream {
        make(
            target: target, credentials: credentials, upstream: upstream,
            resolveTarget: TranslationTarget.nucleicResolver)
    }

    /// ``makeDispatching(activeTranslationTargets:credentials:upstream:anthropicUpstream:resolveTarget:)``
    /// under Nucleic's override keys.
    public static func makeDispatching(
        activeTranslationTargets: @escaping ActiveTranslationTargets,
        credentials: @escaping CredentialResolver,
        upstream: @escaping ProviderUpstream = liveProviderUpstream,
        anthropicUpstream: @escaping ClaudeTokenProxy.Upstream = ClaudeTokenProxy.liveUpstream
    ) -> ClaudeTokenProxy.Upstream {
        makeDispatching(
            activeTranslationTargets: activeTranslationTargets, credentials: credentials,
            upstream: upstream, anthropicUpstream: anthropicUpstream,
            resolveTarget: TranslationTarget.nucleicResolver)
    }
}

extension ClaudeTokenProxy {
    /// The label of the queue confining a streamed request body's upload pump.
    static let uploadPumpQueueLabel = "xyz.blakeslee.nucleic.claude-token-proxy.upload-pump"

    /// The app's token proxies log to its "claudeauth" category and label their upload pumps with
    /// Nucleic's queue label.
    public init(
        tokenProvider: @escaping TokenProvider,
        upstream: @escaping Upstream = ClaudeTokenProxy.liveUpstream
    ) {
        self.init(
            tokenProvider: tokenProvider, upstream: upstream, log: NucleicLogSink.claudeAuth,
            uploadPumpQueueLabel: ClaudeTokenProxy.uploadPumpQueueLabel)
    }
}
