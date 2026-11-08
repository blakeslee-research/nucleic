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

    @Test func inheritsTransportUnlessNoteOverridesIt() {
        let activity = HydrangeaNetworkActivity()
        activity.observePeers(old: [], new: [peer()], at: t0)
        activity.note(kind: .cast, peerID: "mac", direction: .outbound, summary: "Inherited", at: t0)
        activity.note(kind: .cast, peerID: "mac", direction: .outbound, transport: .lan,
                      summary: "Same flow", at: t0.addingTimeInterval(1))
        activity.note(kind: .cast, peerID: "mac", direction: .outbound, transport: .relay,
                      summary: "Explicit", at: t0.addingTimeInterval(2))
        let casts = activity.flows(forPeer: "mac").filter { $0.key.kind == .cast }
        #expect(casts.count == 2)
        #expect(casts.first?.key.transport == .relay)
        #expect(casts.last?.eventCount == 2)
        #expect(activity.peerLinks["mac"]?.transport == .lan)
        #expect(activity.peerLinks["mac"]?.lastSeen == t0.addingTimeInterval(2))
    }

    @Test func peerDiffsEmitOneEventPerTransition() {
        let activity = HydrangeaNetworkActivity()
        let lan = peer()
        let relay = peer(label: "Updated", transport: .relay)
        let offline = peer(label: "Offline", connected: false, transport: nil)
        activity.observePeers(old: [], new: [lan], at: t0)
        activity.observePeers(old: [lan], new: [lan], at: t0.addingTimeInterval(1))
        #expect(activity.timeline.count == 1)
        activity.observePeers(old: [lan], new: [relay], at: t0.addingTimeInterval(2))
        #expect(activity.timeline.count == 2)
        #expect(activity.peerLinks["mac"]?.since == t0)
        #expect(activity.peerLinks["mac"]?.label == "Updated")
        #expect(activity.peerLinks["mac"]?.transport == .relay)
        activity.observePeers(old: [relay], new: [offline], at: t0.addingTimeInterval(3))
        #expect(activity.timeline.map(\.summary) == ["Connected via Direct (LAN)", "Switched to Relay", "Disconnected"])
        #expect(activity.peerLinks["mac"]?.online == false)
        #expect(activity.peerLinks["mac"]?.label == "Offline")
        #expect(activity.timeline.last?.key.transport == .relay)
        #expect(activity.flows[activity.timeline.last!.key]?.state == .idle)
        activity.observePeers(old: [offline], new: [relay], at: t0.addingTimeInterval(4))
        #expect(activity.peerLinks["mac"]?.since == t0.addingTimeInterval(4))
        activity.observePeers(old: [relay], new: [], at: t0.addingTimeInterval(5))
        #expect(activity.timeline.count == 5)
        #expect(activity.timeline.last?.summary == "Disconnected")
    }

    @Test func labelsRefreshWithoutLinkEvents() {
        let activity = HydrangeaNetworkActivity()
        activity.observePeers(old: [], new: [peer()], at: t0)
        activity.observePeers(old: [peer()], new: [peer(label: "Renamed")], at: t0.addingTimeInterval(1))
        #expect(activity.timeline.count == 1)
        #expect(activity.peerLinks["mac"]?.label == "Renamed")
        #expect(activity.peerLinks["mac"]?.lastSeen == t0.addingTimeInterval(1))
    }

    @Test func inboundAddRemoveExcludesDialedPeers() {
        let activity = HydrangeaNetworkActivity()
        activity.observePeers(old: [], new: [peer()], at: t0)
        activity.observeInbound(deviceIDs: ["phone", "mac"], labels: ["phone": "Phone"], at: t0.addingTimeInterval(1))
        #expect(activity.timeline.count == 2)
        #expect(activity.timeline.last?.summary == "Inbound connection")
        #expect(activity.timeline.last?.key.direction == .inbound)
        #expect(activity.peerLinks["phone"]?.inbound == true)
        #expect(activity.peerLinks["phone"]?.transport == nil)
        #expect(activity.peerLinks["mac"]?.inbound == false)
        #expect(activity.peerLinks["mac"]?.lastSeen == t0.addingTimeInterval(1))
        activity.observeInbound(deviceIDs: ["phone", "mac"], labels: ["phone": "New phone"], at: t0.addingTimeInterval(2))
        #expect(activity.timeline.count == 2)
        #expect(activity.peerLinks["phone"]?.label == "New phone")
        activity.observeInbound(deviceIDs: [], labels: [:], at: t0.addingTimeInterval(3))
        #expect(activity.timeline.count == 3)
        #expect(activity.timeline.last?.summary == "Inbound connection closed")
        #expect(activity.peerLinks["phone"]?.online == false)
        #expect(activity.peerLinks["mac"]?.online == true)
        activity.observeInbound(deviceIDs: ["phone"], labels: [:], at: t0.addingTimeInterval(4))
        #expect(activity.timeline.count == 4)
        #expect(activity.peerLinks["phone"]?.online == true)
    }

    @Test func liveAndRecentRespectWindowBoundariesAndSort() {
        let clock = Clock(t0)
        let activity = HydrangeaNetworkActivity(now: { clock.now }, liveWindow: 30, retention: 60)
        activity.note(kind: .dispatch, direction: .outbound, summary: "Dispatch")
        activity.note(kind: .cast, direction: .outbound, summary: "Cast")
        clock.now = t0.addingTimeInterval(29.999)
        #expect(activity.liveFlows().map(\.key.kind) == [.cast, .dispatch])
        clock.now = t0.addingTimeInterval(30)
        #expect(activity.liveFlows().isEmpty)
        clock.now = t0.addingTimeInterval(30.001)
        #expect(activity.liveFlows().isEmpty)
        #expect(activity.recentFlows().count == 2)
        #expect(activity.recentFlows(at: t0.addingTimeInterval(60)).count == 2)
        #expect(activity.recentFlows(at: t0.addingTimeInterval(60.001)).isEmpty)
    }

    @Test func edgeIntensitySplitsBothAndBreaksKindTiesByNewest() throws {
        let activity = HydrangeaNetworkActivity(liveWindow: 30)
        activity.note(kind: .link, peerID: "z", direction: .both, summary: "Link", at: t0)
        activity.note(kind: .cast, peerID: "z", direction: .outbound, summary: "Cast", at: t0.addingTimeInterval(5))
        activity.note(kind: .presence, peerID: "a", direction: .inbound, summary: "Presence", at: t0.addingTimeInterval(10))
        activity.note(kind: .cast, direction: .outbound, summary: "Broadcast", at: t0.addingTimeInterval(15))
        let edges = activity.edgeActivity(at: t0.addingTimeInterval(15))
        #expect(edges.map(\.id) == ["a|inbound", "z|inbound", "z|outbound"])
        let inbound = try #require(edges.first { $0.id == "z|inbound" })
        let outbound = try #require(edges.first { $0.id == "z|outbound" })
        #expect(inbound.intensity == 0.5)
        #expect(inbound.eventCount == 1)
        #expect(inbound.dominantKind == .link)
        #expect(abs(outbound.intensity - 2.0 / 3.0) < 0.000001)
        #expect(outbound.eventCount == 2)
        #expect(outbound.dominantKind == .cast)
        #expect(outbound.lastAt == t0.addingTimeInterval(5))
        #expect(activity.edgeActivity(at: t0.addingTimeInterval(30)).map(\.id) == ["a|inbound", "z|outbound"])
        #expect(activity.edgeActivity(at: t0.addingTimeInterval(40)).isEmpty)
        #expect(activity.edgeActivity(at: t0).allSatisfy { $0.intensity == 1 })
    }

    @Test func edgeDominanceCountsEventsAndHandlesOutOfOrderTimestamps() {
        let activity = HydrangeaNetworkActivity(liveWindow: 30)
        activity.note(kind: .dispatch, peerID: "p", direction: .outbound, summary: "Newest", at: t0.addingTimeInterval(10))
        activity.note(kind: .cast, peerID: "p", direction: .outbound, summary: "Older", at: t0)
        #expect(activity.edgeActivity(at: t0.addingTimeInterval(15)).first?.dominantKind == .dispatch)
        activity.note(kind: .cast, peerID: "p", direction: .outbound, summary: "More frequent", at: t0)
        #expect(activity.edgeActivity(at: t0.addingTimeInterval(15)).first?.dominantKind == .cast)
        #expect(activity.edgeActivity(at: t0.addingTimeInterval(30)).first?.eventCount == 1)
        activity.note(kind: .presence, peerID: "p", direction: .outbound, summary: "Same time", at: t0.addingTimeInterval(10))
        #expect(activity.edgeActivity(at: t0.addingTimeInterval(30)).first?.dominantKind == .presence)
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

    @Test func clearPreservesLifetimeTotalsOnlineLinksAndSequence() {
        let activity = HydrangeaNetworkActivity()
        activity.observePeers(old: [], new: [peer()], at: t0)
        activity.observeInbound(deviceIDs: ["phone"], labels: [:], at: t0)
        activity.observeInbound(deviceIDs: [], labels: [:], at: t0)
        activity.note(kind: .cast, direction: .outbound, bytes: 200, summary: "Before", at: t0)
        activity.clear()
        #expect(activity.flows.isEmpty)
        #expect(activity.timeline.isEmpty)
        #expect(activity.edgeActivity(at: t0).isEmpty)
        #expect(Set(activity.peerLinks.keys) == ["mac"])
        #expect(activity.totalsByKind[.link] == 3)
        #expect(activity.totalBytesByKind[.cast] == 200)
        activity.note(kind: .cast, direction: .outbound, bytes: 50, summary: "After", at: t0)
        #expect(activity.timeline.map(\.seq) == [5])
        #expect(activity.totalsByKind[.cast] == 2)
        #expect(activity.totalBytesByKind[.cast] == 250)
    }

    @Test func timelineCapacityKeepsNewestAndTrimsEdgeIndex() {
        let activity = HydrangeaNetworkActivity(timelineCapacity: 2)
        for index in 1...3 {
            activity.note(kind: .cast, peerID: "p", direction: .outbound,
                          summary: "Event \(index)", at: t0)
        }
        #expect(activity.timeline.map(\.seq) == [2, 3])
        #expect(activity.timeline.map(\.summary) == ["Event 2", "Event 3"])
        #expect(activity.edgeActivity(at: t0).first?.eventCount == 2)
        #expect(activity.flows.values.first?.eventCount == 3)
        #expect(activity.totalsByKind[.cast] == 3)
        let empty = HydrangeaNetworkActivity(timelineCapacity: 0)
        empty.note(kind: .cast, peerID: "p", direction: .outbound, summary: "No timeline", at: t0)
        #expect(empty.timeline.isEmpty)
        #expect(empty.edgeActivity(at: t0).isEmpty)
    }

    @Test func noteSelfBoundsWithoutExplicitPrune() {
        let clock = Clock(t0)
        let activity = HydrangeaNetworkActivity(now: { clock.now })
        for index in 0..<2000 {
            clock.now = t0.addingTimeInterval(Double(index) * 0.01)
            activity.note(kind: .cast, peerID: "p\(index)", direction: .outbound, summary: "Cast")
        }
        #expect(activity.flows.count <= HydrangeaNetworkActivity.flowCapacity)
        #expect(activity.flows.keys.contains { $0.peerID == "p1999" })
        #expect(!activity.flows.keys.contains { $0.peerID == "p0" })
        for index in 0..<400 {
            let at = clock.now.addingTimeInterval(Double(index) * 0.01)
            activity.observePeers(old: [], new: [peer("d\(index)")], at: at)
            activity.observePeers(old: [peer("d\(index)")], new: [], at: at)
        }
        #expect(activity.peerLinks.values.filter { !$0.online }.count <= HydrangeaNetworkActivity.offlineLinkCapacity)
        #expect(activity.peerLinks["d399"] != nil)
        #expect(activity.flows.count <= HydrangeaNetworkActivity.flowCapacity)
        // The periodic retention pass runs from `note` alone once data ages out.
        clock.now = clock.now.addingTimeInterval(700)
        for _ in 0..<HydrangeaNetworkActivity.pruneInterval {
            activity.note(kind: .dispatch, direction: .outbound, summary: "Later")
        }
        #expect(activity.flows.count == 1)
        #expect(activity.peerLinks.isEmpty)
    }

    @Test func olderTimestampDoesNotRegressFlow() throws {
        let activity = HydrangeaNetworkActivity()
        activity.note(kind: .cast, peerID: "mac", peerLabel: "Studio", direction: .outbound,
                      summary: "Newer", at: t0.addingTimeInterval(10))
        activity.note(kind: .cast, peerID: "mac", peerLabel: "Stale", direction: .outbound,
                      summary: "Older", state: .failed, at: t0)
        let flow = try #require(activity.flows.values.first)
        #expect(flow.firstAt == t0)
        #expect(flow.lastAt == t0.addingTimeInterval(10))
        #expect(flow.state == .active)
        #expect(flow.lastDetail == "Newer")
        #expect(flow.peerLabel == "Studio")
        #expect(flow.eventCount == 2)
        #expect(activity.timeline.map(\.seq) == [1, 2])
        #expect(activity.lastEventAt == t0.addingTimeInterval(10))
        activity.note(kind: .cast, peerID: "mac", direction: .outbound, summary: "Same instant",
                      state: .idle, at: t0.addingTimeInterval(10), detail: "Longer form")
        #expect(activity.flows.values.first?.state == .idle)
        #expect(activity.flows.values.first?.lastDetail == "Longer form")
        #expect(activity.timeline.last?.detail == "Longer form")
    }

    @Test func inboundLinkUpgradesInPlaceWhenDialed() throws {
        let activity = HydrangeaNetworkActivity()
        activity.observeInbound(deviceIDs: ["mac"], labels: ["mac": "Studio"], at: t0)
        activity.observePeers(old: [], new: [peer()], at: t0.addingTimeInterval(5))
        #expect(activity.timeline.map(\.summary) == ["Inbound connection", "Connected via Direct (LAN) (was inbound-only)"])
        let link = try #require(activity.peerLinks["mac"])
        #expect(link.inbound == false)
        #expect(link.online)
        #expect(link.transport == .lan)
        #expect(link.since == t0)
        // Inbound churn is invisible while the dialed link is online.
        activity.observeInbound(deviceIDs: [], labels: [:], at: t0.addingTimeInterval(6))
        activity.observeInbound(deviceIDs: ["mac"], labels: [:], at: t0.addingTimeInterval(7))
        #expect(activity.timeline.count == 2)
        #expect(activity.peerLinks["mac"]?.online == true)
        // Once the dialed link drops, a still-present inbound connection is reported again.
        activity.observePeers(old: [peer()], new: [], at: t0.addingTimeInterval(8))
        activity.observeInbound(deviceIDs: ["mac"], labels: [:], at: t0.addingTimeInterval(9))
        #expect(activity.timeline.map(\.summary).suffix(2) == ["Disconnected", "Inbound connection"])
        #expect(activity.peerLinks["mac"]?.inbound == true)
        #expect(activity.peerLinks["mac"]?.online == true)
    }

    @Test func idleAndFailedEventsDoNotAnimateEdges() {
        let activity = HydrangeaNetworkActivity(liveWindow: 30)
        activity.note(kind: .cast, peerID: "p", direction: .outbound, summary: "Publish failed",
                      level: .error, state: .failed, at: t0)
        activity.note(kind: .presence, peerID: "q", direction: .inbound, summary: "Presence withdrawn",
                      state: .idle, at: t0)
        #expect(activity.edgeActivity(at: t0).isEmpty)
        #expect(activity.timeline.map(\.state) == [.failed, .idle])
        #expect(activity.flows.count == 2)
        activity.note(kind: .dispatch, peerID: "p", direction: .outbound, summary: "Dispatch", at: t0)
        let edges = activity.edgeActivity(at: t0)
        #expect(edges.map(\.id) == ["p|outbound"])
        #expect(edges.first?.eventCount == 1)
        #expect(edges.first?.dominantKind == .dispatch)
    }

    @Test func reportLinesListNewestTimelineRowsAndLiveLinks() {
        let activity = HydrangeaNetworkActivity()
        activity.observePeers(old: [], new: [peer()], at: t0)
        activity.note(kind: .cast, peerID: "mac", peerLabel: "Studio", direction: .outbound,
                      items: 2, bytes: 120, summary: "Published 2 cast(s)", at: t0.addingTimeInterval(1))
        activity.note(kind: .dispatch, direction: .outbound, summary: "Queued", at: t0.addingTimeInterval(2))
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm:ss"
        let lines = activity.reportLines(limit: 2)
        #expect(lines == [
            "Timeline (newest 2 of 3, oldest first):",
            "\(clock.string(from: t0.addingTimeInterval(1))) cast outbound Studio [mac] Published 2 cast(s) [2/120 B]",
            "\(clock.string(from: t0.addingTimeInterval(2))) dispatch outbound — Queued [1]",
            "Live peer links:",
            "Studio [mac] dialed via Direct (LAN) since \(clock.string(from: t0))",
        ])
        #expect(HydrangeaNetworkActivity().reportLines() == [
            "Timeline (newest 0 of 0, oldest first):", "(no events recorded)", "Live peer links:", "(none)",
        ])
    }

    @Test func kindsSortInDeclarationOrderAndHaveLabelsAndSymbols() {
        #expect(HydrangeaNetworkFlowKind.allCases.reversed().sorted() == HydrangeaNetworkFlowKind.allCases)
        #expect(HydrangeaNetworkFlowKind.allCases.map(\.label) == [
            "Link", "Cast", "Presence", "Transfer", "Dispatch", "Project key", "Replication",
            "Rebuild", "Transcript mirror", "Relay room", "Pairing", "Transport", "Durability",
            "Garbage collection", "App message", "Worktree mirror",
        ])
        #expect(HydrangeaNetworkFlowKind.allCases.allSatisfy { !$0.systemImage.isEmpty })
    }
}
