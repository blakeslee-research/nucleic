import Foundation
import HydrangeaRuntime

@testable import HydrangeaPluginClaude

// The proxy and translation suites' host (A2 P8): a host with no log and test-only override keys,
// so the suites keep the call shapes they had when the proxy lived in the app.

extension ClaudeTokenProxy {
    init(
        tokenProvider: @escaping TokenProvider,
        upstream: @escaping Upstream = ClaudeTokenProxy.liveUpstream
    ) {
        self.init(tokenProvider: tokenProvider, upstream: upstream, log: HydrangeaDiscardingLogSink())
    }

    init(tokenProvider: @escaping TokenProvider, upstream: @escaping Upstream, limitPolicy: LimitPolicy) {
        self.init(
            tokenProvider: tokenProvider, upstream: upstream, limitPolicy: limitPolicy,
            log: HydrangeaDiscardingLogSink())
    }
}

extension TranslationTarget.UpstreamOverrideKeys {
    /// The suites' override keys (a host names its own; the app's are `NUCLEIC_TRANSLATION_*`).
    static let tests = TranslationTarget.UpstreamOverrideKeys(
        openAI: "TEST_TRANSLATION_OPENAI_UPSTREAM", xAI: "TEST_TRANSLATION_XAI_UPSTREAM")
}

extension TranslationTarget {
    /// ``forSKU(_:overrideKeys:environment:)`` under the suites' keys.
    static func forSKU(_ sku: String?, environment: Environment) -> TranslationTarget? {
        forSKU(sku, overrideKeys: .tests, environment: environment)
    }
}
