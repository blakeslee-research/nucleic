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

    @Test("set replaces one key and removal leaves siblings intact")
    func mutationBehavior() {
        let first = NucleicProjectionSessionKey(
            hostID: "host", sessionID: SessionID(rawValue: "one"))
        let second = NucleicProjectionSessionKey(
            hostID: "host", sessionID: SessionID(rawValue: "two"))
        var store = NucleicViewerOverlayStore()
        store.set(NucleicViewerOverlay(unseenCompletion: true), for: first)
        store.set(NucleicViewerOverlay(keywords: ["two"]), for: second)
        store.set(NucleicViewerOverlay(keywords: ["updated"]), for: first)
        #expect(store[first]?.unseenCompletion == false)
        #expect(store[first]?.keywords == ["updated"])
        #expect(store[second]?.keywords == ["two"])

        store.remove(for: first)
        #expect(store[first] == nil)
        #expect(store[second] != nil)
        store.removeAll()
        #expect(store.snapshot.sessions.isEmpty)
    }
}
