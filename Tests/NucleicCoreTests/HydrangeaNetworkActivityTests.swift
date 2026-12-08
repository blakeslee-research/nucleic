import Foundation
import Testing
import HydrangeaProtocol

@testable import NucleicCore

@MainActor
@Suite("Hydrangea network activity", .serialized)
struct HydrangeaNetworkActivityTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private final class Clock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    private func peer(_ id: String = "mac", label: String? = "Studio", connected: Bool = true,
                      transport: SyncTransportHint? = .lan) -> HydrangeaNetworkPeerObservation {
        HydrangeaNetworkPeerObservation(deviceID: id, label: label, connected: connected, transport: transport)
    }

    @Test func noteUpsertsAndSumsOnlyKnownBytes() throws {
        let clock = Clock(t0)
        let activity = HydrangeaNetworkActivity(now: { clock.now })
        activity.note(kind: .cast, peerID: "mac", peerLabel: "Studio", direction: .outbound,
                      items: 2, summary: "Unknown volume")
        #expect(activity.flows.values.first?.bytes == nil)
        #expect(activity.totalBytesByKind[.cast] == nil)
        clock.now = t0.addingTimeInterval(1)
        activity.note(kind: .cast, peerID: "mac", direction: .outbound, items: 3, bytes: 120, summary: "Known volume")
        activity.note(kind: .cast, peerID: "mac", peerLabel: "Renamed", direction: .outbound,
                      items: 0, bytes: 80, summary: "Failed", level: .error, state: .failed)
        clock.now = t0.addingTimeInterval(2)
        activity.note(kind: .cast, peerID: "mac", direction: .outbound, summary: "Unknown again", state: .idle)
        let flow = try #require(activity.flows.values.first)
        #expect(activity.flows.count == 1)
        #expect(flow.firstAt == t0)
        #expect(flow.lastAt == clock.now)
        #expect(flow.eventCount == 4)
        #expect(flow.itemCount == 6)
        #expect(flow.bytes == 200)
        #expect(flow.peerLabel == "Renamed")
        #expect(flow.lastDetail == "Unknown again")
        #expect(flow.state == .idle)
        #expect(activity.timeline[2].level == .error)
        #expect(activity.timeline[2].items == 0)
        #expect(activity.timeline[2].bytes == 80)
        #expect(activity.totalsByKind[.cast] == 4)
        #expect(activity.totalBytesByKind[.cast] == 200)
        #expect(activity.lastEventAt == clock.now)
    }

    @Test func pruneDropsExpiredDataAndOfflineLinksButKeepsOnlineLinks() {
        let activity = HydrangeaNetworkActivity(retention: 60)
        activity.observePeers(old: [], new: [peer("online"), peer("offline")], at: t0)
        activity.observePeers(old: [peer("offline")], new: [], at: t0)
        activity.note(kind: .cast, direction: .outbound, summary: "Recent", at: t0.addingTimeInterval(60))
        activity.prune(at: t0.addingTimeInterval(60))
        #expect(activity.peerLinks.count == 2)
        #expect(activity.timeline.count == 4)
        activity.prune(at: t0.addingTimeInterval(60.001))
        #expect(Set(activity.peerLinks.keys) == ["online"])
        #expect(activity.flows.count == 1)
        #expect(activity.timeline.map(\.summary) == ["Recent"])
        #expect(activity.edgeActivity(at: t0).isEmpty)
        #expect(activity.totalsByKind[.link] == 3)
    }

}
