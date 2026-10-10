import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity
import HydrangeaNode

@testable import NucleicApp
@testable import NucleicCore

/// The Network activity viewer's rules, without a window: how a peer is named, what the status
/// line says, how old things are, and which rows a filter keeps and in what order. The section is
/// a thin shell over `HydrangeaNetworkActivityPresentation`; if these are right the lists are.
@Suite("Hydrangea network activity section")
struct HydrangeaNetworkActivitySectionTests {
    typealias Presentation = HydrangeaNetworkActivityPresentation

    // MARK: Fixtures

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let peerA = "aaaaaaaa11112222"
    private let peerB = "bbbbbbbb33334444"

    private func flow(
        _ kind: HydrangeaNetworkFlowKind = .cast, peer: String? = nil, label: String? = nil,
        direction: HydrangeaNetworkFlowDirection = .outbound, transport: SyncTransportHint? = nil,
        ago: TimeInterval = 0, count: Int = 1, bytes: Int64? = nil,
        state: HydrangeaNetworkFlowState = .active, detail: String? = nil
    ) -> HydrangeaNetworkFlow {
        HydrangeaNetworkFlow(
            key: HydrangeaNetworkFlowKey(
                peerID: peer, transport: transport, kind: kind, direction: direction),
            peerLabel: label, firstAt: t0.addingTimeInterval(-ago - 1),
            lastAt: t0.addingTimeInterval(-ago), eventCount: count, itemCount: count,
            bytes: bytes, state: state, lastDetail: detail)
    }

    private func event(
        _ seq: UInt64, _ kind: HydrangeaNetworkFlowKind = .cast,
        level: MeshDiagnosticsEvent.Level = .info, peer: String? = nil, items: Int = 1,
        bytes: Int64? = nil
    ) -> HydrangeaNetworkActivityEvent {
        HydrangeaNetworkActivityEvent(
            seq: seq, at: t0.addingTimeInterval(Double(seq)),
            key: HydrangeaNetworkFlowKey(
                peerID: peer, transport: nil, kind: kind, direction: .outbound),
            peerLabel: nil, summary: "event \(seq)", level: level, items: items, bytes: bytes)
    }

    private func edge(
        _ peer: String, kind: HydrangeaNetworkFlowKind, intensity: Double = 0.5,
        direction: HydrangeaNetworkFlowDirection = .outbound
    ) -> HydrangeaNetworkEdgeActivity {
        HydrangeaNetworkEdgeActivity(
            peerID: peer, direction: direction, intensity: intensity, dominantKind: kind,
            eventCount: 1, lastAt: t0)
    }

    // MARK: Naming

    @Test func nilPeerOutboundIsABroadcast() {
        #expect(Presentation.peerName(peerID: nil, label: nil, direction: .outbound) == "Broadcast")
    }

    @Test func nilPeerInboundOrBothIsThisMac() {
        #expect(Presentation.peerName(peerID: nil, label: nil, direction: .inbound) == "This Mac")
        #expect(Presentation.peerName(peerID: nil, label: nil, direction: .both) == "This Mac")
    }

    @Test func aLabelNamesThePeer() {
        #expect(Presentation.peerName(peerID: peerA, label: "Studio", direction: .outbound) == "Studio")
        #expect(Presentation.peerName(peerID: peerA, label: "Studio", direction: .inbound) == "Studio")
    }

    @Test func aPeerWithoutALabelIsItsIDPrefix() {
        #expect(Presentation.peerName(peerID: peerA, label: nil, direction: .outbound) == "aaaaaaaa")
        #expect(Presentation.peerName(peerID: "abc", label: nil, direction: .inbound) == "abc")
    }

    @Test func aBlankLabelFallsBackToTheIDPrefix() {
        #expect(Presentation.peerName(peerID: peerA, label: "", direction: .outbound) == "aaaaaaaa")
        #expect(Presentation.peerName(peerID: peerA, label: "  \n", direction: .outbound) == "aaaaaaaa")
    }

    // MARK: Direction

    @Test func directionGlyphs() {
        #expect(Presentation.directionGlyph(.outbound) == "arrow.up.right")
        #expect(Presentation.directionGlyph(.inbound) == "arrow.down.left")
        #expect(Presentation.directionGlyph(.both) == "arrow.left.arrow.right")
    }

    @Test func directionWordsForVoiceOver() {
        #expect(Presentation.directionWord(.outbound) == "outbound")
        #expect(Presentation.directionWord(.inbound) == "inbound")
        #expect(Presentation.directionWord(.both) == "both ways")
    }

    @Test func flowRowsReadAsKindDirectionPeerAndCount() {
        let many = flow(.cast, peer: peerA, label: "Studio", direction: .outbound, count: 12)
        #expect(Presentation.flowAccessibilityLabel(many) == "Cast outbound Studio, 12 events")
        let one = flow(.transfer, peer: peerB, direction: .inbound, count: 1)
        #expect(Presentation.flowAccessibilityLabel(one) == "Transfer inbound bbbbbbbb, 1 event")
        let local = flow(.appMessage, peer: nil, direction: .both, count: 2)
        #expect(Presentation.flowAccessibilityLabel(local) == "App message both ways This Mac, 2 events")
    }

    // MARK: Status line

    @Test func statusLineSingulars() {
        let text = Presentation.statusLine(
            peerCount: 1, liveFlowCount: 1, lastActivity: t0, now: t0)
        #expect(text == "1 peer linked · 1 live flow · last activity just now")
    }

    @Test func statusLinePlurals() {
        let text = Presentation.statusLine(
            peerCount: 3, liveFlowCount: 2, lastActivity: t0, now: t0.addingTimeInterval(12))
        #expect(text == "3 peers linked · 2 live flows · last activity 12s ago")
    }

    @Test func statusLineWithNothingYet() {
        let text = Presentation.statusLine(
            peerCount: 0, liveFlowCount: 0, lastActivity: nil, now: t0)
        #expect(text == "0 peers linked · 0 live flows · last activity none yet")
    }

    /// Only flows that are both recent and still `.active` make the status dot green: a link that
    /// just failed or disconnected is recent, not live.
    @Test func onlyActiveFlowsInsideTheWindowCountAsLive() {
        let flows = [
            flow(.cast, peer: peerA, ago: 1, state: .active),
            flow(.presence, peer: peerA, ago: 1, state: .idle),
            flow(.transfer, peer: peerB, ago: 1, state: .failed),
            flow(.link, peer: peerB, ago: 300, state: .active),
        ]
        #expect(Presentation.liveFlowCount(flows, now: t0, liveWindow: 30) == 1)
        #expect(Presentation.liveFlowCount([], now: t0, liveWindow: 30) == 0)
        #expect(Presentation.liveFlowCount(Array(flows.dropFirst()), now: t0, liveWindow: 30) == 0)
    }

    @Test func idleAndFailedFlowsWearAMarkerAndActiveOnesDont() {
        #expect(Presentation.stateMarker(.active) == nil)
        #expect(Presentation.stateMarker(.idle) == "Idle")
        #expect(Presentation.stateMarker(.failed) == "Failed")
    }

    /// The section clears `animating` whenever this is false, so returning to the map (or turning
    /// Reduce Motion off) never finds it already running.
    @Test func animationIsOnlyAllowedOnTheMapWithMotionOn() {
        #expect(Presentation.animationAllowed(mode: .map, reduceMotion: false))
        #expect(!Presentation.animationAllowed(mode: .map, reduceMotion: true))
        #expect(!Presentation.animationAllowed(mode: .flows, reduceMotion: false))
        #expect(!Presentation.animationAllowed(mode: .timeline, reduceMotion: false))
        #expect(!Presentation.animationAllowed(mode: .flows, reduceMotion: true))
    }

    @Test func theMapLegendExplainsOnlyTheDashedLinesItDraws() {
        func edge(_ kind: MeshGraph.Edge.Kind, online: Bool = true) -> MeshGraph.Edge {
            MeshGraph.Edge(from: "a", to: "b", kind: kind, online: online)
        }
        func graph(_ edges: [MeshGraph.Edge]) -> MeshGraph { MeshGraph(nodes: [], edges: edges) }
        let none = Presentation.mapLineLegend(graph: graph([edge(.dialed), edge(.inbound)]))
        #expect(!none.reported && !none.notConnected)
        let reported = Presentation.mapLineLegend(graph: graph([edge(.reported)]))
        #expect(reported.reported && !reported.notConnected)
        let down = Presentation.mapLineLegend(graph: graph([edge(.dialed, online: false)]))
        #expect(!down.reported && down.notConnected)
        let both = Presentation.mapLineLegend(
            graph: graph([edge(.reported), edge(.dialed, online: false)]))
        #expect(both.reported && both.notConnected)
        let empty = Presentation.mapLineLegend(graph: MeshGraph())
        #expect(!empty.reported && !empty.notConnected)
    }

    @Test func emptyNoticeSaysWhyThereIsNothing() {
        #expect(Presentation.emptyNotice(syncRunning: false, hasActivity: false)
            == "Hydrangea networking is off, so there is nothing to show.")
        // Off wins even over stale activity: the numbers on screen would otherwise look live.
        #expect(Presentation.emptyNotice(syncRunning: false, hasActivity: true)
            == "Hydrangea networking is off, so there is nothing to show.")
        #expect(Presentation.emptyNotice(syncRunning: true, hasActivity: false)
            == "No network activity yet. Flows appear here as this Mac talks to its peers.")
        #expect(Presentation.emptyNotice(syncRunning: true, hasActivity: true) == nil)
    }

    // MARK: Time

    @Test func relativeTimeThresholds() {
        func text(_ seconds: TimeInterval) -> String {
            Presentation.relativeTime(since: t0, now: t0.addingTimeInterval(seconds))
        }
        #expect(text(0) == "just now")
        #expect(text(4.9) == "just now")
        #expect(text(5) == "5s ago")
        #expect(text(59.9) == "59s ago")
        #expect(text(60) == "1m ago")
        #expect(text(119) == "1m ago")
        #expect(text(3599) == "59m ago")
        #expect(text(3600) == "1h ago")
        #expect(text(7300) == "2h ago")
    }

    @Test func relativeTimeShrugsOffAClockThatRanBackwards() {
        #expect(Presentation.relativeTime(since: t0, now: t0.addingTimeInterval(-30)) == "just now")
    }

    @Test func relativeTimeSurvivesAbsurdDates() {
        #expect(Presentation.relativeTime(since: .distantPast, now: t0).hasSuffix("h ago"))
        #expect(Presentation.relativeTime(since: .distantFuture, now: t0) == "just now")
    }

    @Test func clockTimeIsTwentyFourHourAndZeroPadded() {
        let utc = TimeZone(secondsFromGMT: 0)!
        #expect(Presentation.clockTime(t0, in: utc) == "22:13:20")
        // 03:04:05 UTC the same day: every field is a single digit that must be padded.
        #expect(Presentation.clockTime(Date(timeIntervalSince1970: 1_699_931_045), in: utc)
            == "03:04:05")
    }

    @Test func clockTimeFollowsTheTimeZone() {
        let ist = TimeZone(secondsFromGMT: 5 * 3600 + 30 * 60)!
        #expect(Presentation.clockTime(t0, in: ist) == "03:43:20")
    }

    // MARK: Volumes

    @Test func zeroAndNegativeBytesReadAsZero() {
        #expect(Presentation.byteString(0) == "0 bytes")
        #expect(Presentation.byteString(-5) == "0 bytes")
    }

    @Test func bytesUseFileSizeUnits() {
        #expect(Presentation.byteString(512).hasPrefix("512"))
        let megabytes = Presentation.byteString(2_500_000)
        #expect(megabytes.hasPrefix("2"))
        #expect(megabytes.contains("MB"))
        #expect(Presentation.byteString(3_000_000_000).contains("GB"))
    }

    @Test func flowVolumeShowsBytesOnlyWhereKnown() {
        #expect(Presentation.flowVolume(eventCount: 12, bytes: nil) == "×12")
        #expect(Presentation.flowVolume(eventCount: 12, bytes: 2_500_000)
            == "×12 · \(Presentation.byteString(2_500_000))")
    }

    @Test func eventVolumeOnlyForMoreThanOneItemOrKnownBytes() {
        #expect(Presentation.eventVolume(items: 1, bytes: nil) == nil)
        #expect(Presentation.eventVolume(items: 0, bytes: nil) == nil)
        #expect(Presentation.eventVolume(items: 3, bytes: nil) == "3 items")
        #expect(Presentation.eventVolume(items: 1, bytes: 2_500_000)
            == Presentation.byteString(2_500_000))
        #expect(Presentation.eventVolume(items: 3, bytes: 2_500_000)
            == "3 items · \(Presentation.byteString(2_500_000))")
    }

    // MARK: Flows

    @Test func aFlowIsLiveInsideTheWindowAndNotAtIt() {
        let window: TimeInterval = 30
        #expect(Presentation.isLive(flow(ago: 0), now: t0, liveWindow: window))
        #expect(Presentation.isLive(flow(ago: 29.9), now: t0, liveWindow: window))
        #expect(!Presentation.isLive(flow(ago: 30), now: t0, liveWindow: window))
        #expect(!Presentation.isLive(flow(ago: 300), now: t0, liveWindow: window))
    }

    @Test func flowsAreOrderedNewestFirstThenByKindPeerAndDirection() {
        let oldest = flow(.cast, peer: peerA, ago: 20)
        let newest = flow(.transfer, peer: peerA, ago: 1)
        // Same instant: kind decides (cast sorts before transfer), then peer, then direction.
        let tieCast = flow(.cast, peer: peerB, ago: 10)
        let tieTransferA = flow(.transfer, peer: peerA, ago: 10)
        let tieTransferBIn = flow(.transfer, peer: peerB, direction: .inbound, ago: 10)
        let tieTransferBOut = flow(.transfer, peer: peerB, direction: .outbound, ago: 10)
        let ordered = Presentation.ordered(
            [oldest, tieTransferBOut, tieTransferA, newest, tieTransferBIn, tieCast])
        #expect(ordered == [newest, tieCast, tieTransferA, tieTransferBIn, tieTransferBOut, oldest])
    }

    @Test func anEmptyKindFilterKeepsEveryFlow() {
        let flows = [flow(.cast), flow(.transfer), flow(.presence)]
        #expect(Presentation.filterFlows(flows, kinds: []) == flows)
    }

    @Test func aKindFilterKeepsOnlyThoseKinds() {
        let cast = flow(.cast, peer: peerA)
        let transfer = flow(.transfer, peer: peerA)
        let presence = flow(.presence, peer: peerA)
        let kept = Presentation.filterFlows([cast, transfer, presence], kinds: [.cast, .presence])
        #expect(kept == [cast, presence])
    }

    @Test func flowSectionsSplitLiveFromRecentNewestFirst() {
        let liveOld = flow(.cast, peer: peerA, ago: 20)
        let liveNew = flow(.presence, peer: peerB, ago: 2)
        let recentNew = flow(.transfer, peer: peerA, ago: 45)
        let recentOld = flow(.link, peer: peerB, ago: 400)
        let sections = Presentation.flowSections(
            flows: [recentOld, liveOld, recentNew, liveNew], now: t0, liveWindow: 30, kinds: [])
        #expect(sections.live == [liveNew, liveOld])
        #expect(sections.recent == [recentNew, recentOld])
    }

    @Test func flowSectionsNeverListAFlowTwice() {
        let flows = [flow(.cast, ago: 1), flow(.transfer, ago: 100), flow(.link, ago: 5)]
        let sections = Presentation.flowSections(flows: flows, now: t0, liveWindow: 30, kinds: [])
        #expect(sections.live.count + sections.recent.count == flows.count)
        #expect(Set(sections.live.map(\.key)).isDisjoint(with: sections.recent.map(\.key)))
    }

    @Test func flowSectionsApplyTheKindFilterToBothSections() {
        let liveCast = flow(.cast, ago: 1)
        let liveLink = flow(.link, ago: 1)
        let recentCast = flow(.cast, direction: .inbound, ago: 90)
        let recentLink = flow(.link, direction: .inbound, ago: 90)
        let sections = Presentation.flowSections(
            flows: [liveCast, liveLink, recentCast, recentLink], now: t0, liveWindow: 30,
            kinds: [.cast])
        #expect(sections.live == [liveCast])
        #expect(sections.recent == [recentCast])
    }

    // MARK: Grouping

    @Test func groupingKeepsPeersInFirstSeenOrderAndFlowsInInputOrder() {
        // Newest-first input, as `flowSections` produces it: B is the most recently active peer.
        let b1 = flow(.cast, peer: peerB, label: "Beta", ago: 1)
        let a1 = flow(.presence, peer: peerA, label: "Alpha", ago: 2)
        let b2 = flow(.transfer, peer: peerB, label: "Beta", ago: 3)
        let a2 = flow(.link, peer: peerA, label: "Alpha", ago: 4)
        let groups = Presentation.groupByPeer([b1, a1, b2, a2])
        #expect(groups.map(\.title) == ["Beta", "Alpha"])
        #expect(groups[0].flows == [b1, b2])
        #expect(groups[1].flows == [a1, a2])
    }

    @Test func aGroupIsTitledWithTheNewestLabelItsFlowsCarry() {
        let unlabelled = flow(.cast, peer: peerA, ago: 1)
        let renamed = flow(.presence, peer: peerA, label: "Studio", ago: 2)
        let stale = flow(.link, peer: peerA, label: "Old name", ago: 3)
        #expect(Presentation.groupByPeer([unlabelled, renamed, stale]).map(\.title) == ["Studio"])
        #expect(Presentation.groupByPeer([unlabelled]).map(\.title) == ["aaaaaaaa"])
    }

    @Test func peerlessFlowsFormTheirOwnGroups() {
        let broadcast = flow(.cast, peer: nil, direction: .outbound, ago: 1)
        let peer = flow(.cast, peer: peerA, label: "Alpha", ago: 2)
        let local = flow(.appMessage, peer: nil, direction: .inbound, ago: 3)
        let localBoth = flow(.link, peer: nil, direction: .both, ago: 4)
        let groups = Presentation.groupByPeer([broadcast, peer, local, localBoth])
        #expect(groups.map(\.title) == ["Broadcast", "Alpha", "This Mac"])
        #expect(groups[2].flows == [local, localBoth])
        #expect(Set(groups.map(\.id)).count == groups.count)
    }

    @Test func aPeersFlowsOverDifferentTransportsShareAGroup() {
        let lan = flow(.cast, peer: peerA, transport: .lan, ago: 1)
        let relay = flow(.cast, peer: peerA, transport: .relay, ago: 2)
        let groups = Presentation.groupByPeer([lan, relay])
        #expect(groups.count == 1)
        #expect(groups[0].flows == [lan, relay])
    }

    @Test func groupingNothingIsNothing() {
        #expect(Presentation.groupByPeer([]).isEmpty)
    }

    // MARK: Timeline

    @Test func timelineIsNewestFirst() {
        let rows = Presentation.timelineRows(
            [event(1), event(2), event(3)], kinds: [], level: .all, limit: 200)
        #expect(rows.map(\.seq) == [3, 2, 1])
    }

    @Test func timelineKeepsTheNewestLimitAfterFiltering() {
        // 30 casts, then a lone transfer at the start: narrowing to transfers must still find it.
        let timeline = [event(1, .transfer)] + (2...31).map { event(UInt64($0), .cast) }
        let casts = Presentation.timelineRows(timeline, kinds: [.cast], level: .all, limit: 5)
        #expect(casts.map(\.seq) == [31, 30, 29, 28, 27])
        let transfers = Presentation.timelineRows(
            timeline, kinds: [.transfer], level: .all, limit: 5)
        #expect(transfers.map(\.seq) == [1])
    }

    @Test func timelineLevelFilter() {
        let timeline = [
            event(1, level: .info), event(2, level: .warning), event(3, level: .error),
            event(4, level: .info),
        ]
        #expect(Presentation.timelineRows(timeline, kinds: [], level: .all, limit: 200).map(\.seq)
            == [4, 3, 2, 1])
        #expect(Presentation.timelineRows(timeline, kinds: [], level: .warnings, limit: 200).map(\.seq)
            == [3, 2])
        #expect(Presentation.timelineRows(timeline, kinds: [], level: .errors, limit: 200).map(\.seq)
            == [3])
    }

    @Test func timelineFiltersCompose() {
        let timeline = [
            event(1, .cast, level: .error), event(2, .transfer, level: .error),
            event(3, .cast, level: .info), event(4, .cast, level: .warning),
        ]
        let rows = Presentation.timelineRows(
            timeline, kinds: [.cast], level: .warnings, limit: 200)
        #expect(rows.map(\.seq) == [4, 1])
    }

    @Test func timelineLimitEdgeCases() {
        let timeline = [event(1), event(2)]
        #expect(Presentation.timelineRows(timeline, kinds: [], level: .all, limit: 0).isEmpty)
        #expect(Presentation.timelineRows(timeline, kinds: [], level: .all, limit: -3).isEmpty)
        #expect(Presentation.timelineRows(timeline, kinds: [], level: .all, limit: 999).count == 2)
        #expect(Presentation.timelineRows([], kinds: [], level: .all, limit: 200).isEmpty)
    }

    @Test func levelFilterIncludes() {
        #expect(HydrangeaNetworkActivityLevelFilter.all.includes(.info))
        #expect(!HydrangeaNetworkActivityLevelFilter.warnings.includes(.info))
        #expect(HydrangeaNetworkActivityLevelFilter.warnings.includes(.warning))
        #expect(HydrangeaNetworkActivityLevelFilter.warnings.includes(.error))
        #expect(!HydrangeaNetworkActivityLevelFilter.errors.includes(.warning))
        #expect(HydrangeaNetworkActivityLevelFilter.errors.includes(.error))
    }

    // MARK: Node log

    @Test func nodeLogIsNewestFirstAndLimited() {
        let entries = (1...60).map {
            HydrangeaDiagnosticsLogEntry(
                timestamp: t0.addingTimeInterval(Double($0)), subsystem: .server, message: "m\($0)")
        }
        let rows = Presentation.nodeLogRows(entries, limit: Presentation.nodeLogLimit)
        #expect(rows.count == 50)
        #expect(rows.first?.message == "m60")
        #expect(rows.last?.message == "m11")
        #expect(Presentation.nodeLogRows([], limit: 50).isEmpty)
        #expect(Presentation.nodeLogRows(entries, limit: 0).isEmpty)
    }

    @Test func everySubsystemHasItsOwnLabel() {
        let labels = HydrangeaDiagnosticsLogEntry.Subsystem.allCases.map(Presentation.subsystemLabel)
        #expect(labels.allSatisfy { !$0.isEmpty })
        #expect(Set(labels).count == labels.count)
    }

    // MARK: Kind filter and legend

    @Test func kindFilterTitle() {
        #expect(Presentation.kindFilterTitle([]) == "All kinds")
        #expect(Presentation.kindFilterTitle([.transfer]) == "Transfer")
        #expect(Presentation.kindFilterTitle([.transfer, .cast]) == "2 kinds")
        #expect(Presentation.kindFilterTitle(Set(HydrangeaNetworkFlowKind.allCases))
            == "\(HydrangeaNetworkFlowKind.allCases.count) kinds")
    }

    @Test func kindMenuTitleCarriesTheCountWhenThereIsOne() {
        #expect(Presentation.kindMenuTitle(.cast, total: 0) == "Cast")
        #expect(Presentation.kindMenuTitle(.cast, total: 12) == "Cast (12)")
    }

    @Test func legendKindsAreDeduplicatedAndInKindOrder() {
        let activity = [
            edge(peerB, kind: .transfer), edge(peerA, kind: .presence),
            edge(peerA, kind: .cast, direction: .inbound), edge(peerB, kind: .transfer, direction: .inbound),
            edge("cccccccc", kind: .presence),
        ]
        #expect(Presentation.legendKinds(activity: activity) == [.cast, .presence, .transfer])
    }

    @Test func legendSkipsLinksThatAreNoLongerMoving() {
        let activity = [edge(peerA, kind: .cast, intensity: 0), edge(peerB, kind: .transfer)]
        #expect(Presentation.legendKinds(activity: activity) == [.transfer])
        #expect(Presentation.legendKinds(activity: []).isEmpty)
    }

    // MARK: Preferences

    @Test func storageKeysAndModesArePinned() {
        // Persisted in UserDefaults: renaming any of these silently resets a user's choice.
        #expect(HydrangeaNetworkActivityPreferences.modeKey == "nucleic.networkActivity.mode")
        #expect(HydrangeaNetworkActivityPreferences.groupByPeerKey == "nucleic.networkActivity.groupByPeer")
        #expect(HydrangeaNetworkActivityMode.allCases.map(\.rawValue) == ["map", "flows", "timeline"])
        #expect(HydrangeaNetworkActivityMode.allCases.map(\.label) == ["Map", "Flows", "Timeline"])
        #expect(HydrangeaNetworkActivityMode(rawValue: "bogus") == nil)
    }
}
