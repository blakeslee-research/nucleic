import Foundation
import NucleicProjection
import HydrangeaProtocol
import Testing

@Suite("Nucleic viewer overlays")
struct NucleicViewerOverlayTests {
    @Test("store keys viewer state by both host and session")
    func hostQualifiedStorage() {
        let sessionID = SessionID(rawValue: "shared-session")
        let first = NucleicProjectionSessionKey(hostID: "first", sessionID: sessionID)
        let second = NucleicProjectionSessionKey(hostID: "second", sessionID: sessionID)
        let approval = ApprovalID(rawValue: "approval")
        let date = Date(timeIntervalSinceReferenceDate: 100)
        let overlay = NucleicViewerSessionOverlay(
            unseenCompletion: true,
            completionAcknowledgedAt: date,
            keywords: ["swift", "projection"],
            answeredApprovalIDs: [approval])

        var store = NucleicViewerOverlayStore()
        store.set(overlay, for: first)
        #expect(store[first] == overlay)
        #expect(store[second] == nil)
        #expect(store.snapshot.sessions == [first: overlay])
    }

}
