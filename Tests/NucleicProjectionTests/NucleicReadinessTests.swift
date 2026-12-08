import NucleicProjection
import HydrangeaProtocol
import Testing

@Suite("Nucleic projection readiness")
struct NucleicReadinessTests {
    @Test("readiness requires both generic and product capabilities")
    func readinessMatrix() {
        let supported = NucleicFacetCodec.setting(
            NucleicPeerFacet(), namespace: NucleicFacetNamespace.projection)
        let unsupported = NucleicFacetCodec.setting(
            NucleicPeerFacet(version: 1, sessionFacet: 2, projectFacet: 1),
            namespace: NucleicFacetNamespace.projection)

        #expect(NucleicProjectionReadiness.evaluate(
            capabilities: capabilities(true), peerFacets: nil)
            == .requiresUpdate(.missingProductFacet))
        #expect(NucleicProjectionReadiness.evaluate(
            capabilities: capabilities(false), peerFacets: supported)
            == .requiresUpdate(.missingGenericCapability))
        #expect(NucleicProjectionReadiness.evaluate(
            capabilities: capabilities(true), peerFacets: supported) == .ready)
        #expect(NucleicProjectionReadiness.evaluate(
            capabilities: capabilities(true), peerFacets: unsupported)
            == .requiresUpdate(.unsupportedSessionFacetVersion))
        #expect(NucleicProjectionReadiness.evaluate(capabilities: nil, peerFacets: nil)
            == .requiresUpdate(.missingGenericCapability))
        #expect(NucleicProjectionReadiness.evaluate(
            capabilities: capabilities(false), peerFacets: nil)
            == .requiresUpdate(.missingGenericCapability))
    }

    private func capabilities(_ unified: Bool) -> WireCapabilities {
        WireCapabilities(
            canModifyToolInput: false,
            allowAlwaysScopes: [],
            canServeUnifiedProjection: unified)
    }
}
