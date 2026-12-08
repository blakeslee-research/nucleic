import Foundation
import NucleicProjection
import HydrangeaProtocol
import Testing

@Suite("Nucleic facets")
struct NucleicFacetTests {
    @Test("unknown keys and newer versions preserve known fields")
    func forwardDecode() {
        let map: [String: JSONValue] = [
            NucleicFacetNamespace.session: [
                "version": 9,
                "orchestra": true,
                "future": ["nested": "value"],
            ]
        ]
        let decoded: NucleicSessionFacet? = NucleicFacetCodec.decode(
            from: map, namespace: NucleicFacetNamespace.session)
            .value
        #expect(decoded?.version == 9)
        #expect(decoded?.orchestra == true)
        #expect(decoded?.autoShip == nil)
    }

    @Test("missing or malformed required fields reject the facet without throwing")
    func malformedRequired() {
        let wrong: [String: JSONValue] = [
            NucleicFacetNamespace.project: ["version": "one", "isNucleicControlled": true]
        ]
        let missing: [String: JSONValue] = [
            NucleicFacetNamespace.project: ["isNucleicControlled": true]
        ]
        let wrongDecoded: (value: NucleicProjectFacet?, diagnostic: NucleicFacetDiagnostic?) =
            NucleicFacetCodec.decode(
                from: wrong, namespace: NucleicFacetNamespace.project,
                hostID: "host", key: "project")
        let missingDecoded: (value: NucleicProjectFacet?, diagnostic: NucleicFacetDiagnostic?) =
            NucleicFacetCodec.decode(
                from: missing, namespace: NucleicFacetNamespace.project,
                hostID: "host", key: "project")
        #expect(wrongDecoded.value == nil)
        #expect(wrongDecoded.diagnostic == NucleicFacetDiagnostic(
            hostID: "host", key: "project", namespace: NucleicFacetNamespace.project,
            reason: .malformedPayload))
        #expect(missingDecoded.value == nil)
        #expect(missingDecoded.diagnostic?.reason == .malformedPayload)
    }
}
