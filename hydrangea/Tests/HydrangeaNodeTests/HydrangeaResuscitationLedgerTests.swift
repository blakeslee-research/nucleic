import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity

@testable import HydrangeaNode

@Suite struct HydrangeaResuscitationLedgerTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func summary(
        _ id: String, owner: String?, generation: UInt64 = 1, lastSeq: UInt64 = 10,
        revertEpoch: UInt64? = nil, archived: Bool = false, movedTo: String? = nil,
        standby: String? = nil
    ) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: id), projectID: "p1", projectName: "Project",
            backend: .claudeCode, status: .awaitingInput, title: id, branch: "nucleic/\(id)",
            lastSeq: lastSeq, revertEpoch: revertEpoch, diffStat: nil, archived: archived,
            updatedAt: now,
            movedTo: movedTo.map { MovedDestination(deviceID: $0, deviceName: $0) },
            ownership: owner.map { SessionOwnership(ownerDeviceID: $0, generation: generation) },
            standbyDeviceID: standby)
    }

    private func candidate(_ summary: WireSessionSummary) -> HydrangeaResuscitationCandidate {
        HydrangeaResuscitationCandidate(summary: summary, observedAt: now)!
    }

    @Test func aPeerCannotNominateAnotherDevicesSession() {
        let changes = HydrangeaResuscitationLedger.reconcile(
            peers: [HydrangeaResuscitationPeerView(
                deviceID: "mac-b", connected: true, listed: true, sessions: [summary("s1", owner: "mac-c")])],
            known: [:], now: now)
        #expect(changes.isEmpty)
    }

    /// Canary 1041: the welcome marks a peer connected seconds before its `.sessionList` lands, and
    /// the empty rows in between wiped the standby ledger.
    @Test func aConnectedPeerWhoseListHasNotArrivedRemovesNothing() {
        let held = candidate(summary("s1", owner: "mac-b"))
        let changes = HydrangeaResuscitationLedger.reconcile(
            peers: [HydrangeaResuscitationPeerView(
                deviceID: "mac-b", connected: true, listed: false, sessions: [])],
            known: [held.sessionID: held], now: now)
        #expect(changes.isEmpty)
    }

}
