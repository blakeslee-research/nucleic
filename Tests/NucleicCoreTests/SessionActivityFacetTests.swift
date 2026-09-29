import Foundation
import NucleicProjection
import Testing

@testable import NucleicCore

/// A worker's live line crosses the mesh as `NucleicWorkerActivityFacet`, so a peer's Workers panel
/// reads the same reading the owner's does. These pin the mapping both ways.
@Suite("Session activity facet")
struct SessionActivityFacetTests {
    @Test("every kind survives the facet round-trip")
    func roundTrip() {
        let since = Date(timeIntervalSince1970: 1_700_000_000.25)
        for kind in [SessionActivity.Kind.tool, .thinking, .responding, .working] {
            let activity = SessionActivity(
                kind: kind, verb: "Running", detail: kind == .tool ? "make test" : nil,
                toolName: kind == .tool ? "Bash" : nil, toolCallID: nil, since: since)
            let back = SessionActivity(facet: activity.facet)
            #expect(back.kind == kind)
            #expect(back.verb == activity.verb)
            #expect(back.detail == activity.detail)
            #expect(back.toolName == activity.toolName)
            #expect(back.since == since)
        }
    }

    @Test("an unknown kind from a newer owner reads as working")
    func unknownKind() {
        let facet = NucleicWorkerActivityFacet(kind: "dreaming", verb: "Pondering", sinceMs: 0)
        #expect(SessionActivity(facet: facet).kind == .working)
    }
}
