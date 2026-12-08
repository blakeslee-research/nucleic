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

    // MARK: Naming

    // MARK: Direction

    // MARK: Status line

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

    // MARK: Time

    // MARK: Volumes

    // MARK: Flows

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

    // MARK: Grouping

    // MARK: Timeline

    // MARK: Node log

    // MARK: Kind filter and legend

    // MARK: Preferences

}
