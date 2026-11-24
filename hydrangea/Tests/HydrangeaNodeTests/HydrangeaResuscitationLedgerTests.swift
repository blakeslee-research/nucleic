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

    @Test func connectedPeersStampedLiveSessionsBecomeCandidates() {
        let changes = HydrangeaResuscitationLedger.reconcile(
            peers: [HydrangeaResuscitationPeerView(
                deviceID: "mac-b", connected: true, listed: true,
                sessions: [summary("s1", owner: "mac-b"), summary("s2", owner: nil)])],
            known: [:], now: now)
        #expect(changes.upserts.map(\.sessionID) == [SessionID(rawValue: "s1")])
        #expect(changes.removals.isEmpty)
    }

    @Test func aPeerCannotNominateAnotherDevicesSession() {
        let changes = HydrangeaResuscitationLedger.reconcile(
            peers: [HydrangeaResuscitationPeerView(
                deviceID: "mac-b", connected: true, listed: true, sessions: [summary("s1", owner: "mac-c")])],
            known: [:], now: now)
        #expect(changes.isEmpty)
    }

    @Test func aDisconnectedPeerKeepsItsCandidates() {
        let held = candidate(summary("s1", owner: "mac-b"))
        let changes = HydrangeaResuscitationLedger.reconcile(
            peers: [HydrangeaResuscitationPeerView(deviceID: "mac-b", connected: false, listed: false, sessions: [])],
            known: [held.sessionID: held], now: now)
        #expect(changes.isEmpty)
    }

    @Test func unchangedSummariesAreNotRewritten() {
        let s = summary("s1", owner: "mac-b")
        let held = candidate(s)
        let changes = HydrangeaResuscitationLedger.reconcile(
            peers: [HydrangeaResuscitationPeerView(deviceID: "mac-b", connected: true, listed: true, sessions: [s])],
            known: [held.sessionID: held], now: now.addingTimeInterval(60))
        #expect(changes.isEmpty)
    }

    @Test func goneTombstonedArchivedOrUnstampedSessionsAreRemoved() {
        let known = Dictionary(uniqueKeysWithValues: ["gone", "moved", "archived", "unstamped"].map {
            (SessionID(rawValue: $0), candidate(summary($0, owner: "mac-b")))
        })
        let other = candidate(summary("theirs", owner: "mac-c"))
        let changes = HydrangeaResuscitationLedger.reconcile(
            peers: [HydrangeaResuscitationPeerView(
                deviceID: "mac-b", connected: true, listed: true,
                sessions: [
                    summary("moved", owner: nil, movedTo: "mac-c"),
                    summary("archived", owner: "mac-b", archived: true),
                    summary("unstamped", owner: nil),
                ])],
            known: known.merging([other.sessionID: other]) { a, _ in a }, now: now)
        #expect(changes.upserts.isEmpty)
        #expect(changes.removals == Set(["gone", "moved", "archived", "unstamped"].map(SessionID.init(rawValue:))))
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

    @Test func aReceivedEmptyListRemovesThePeersCandidates() {
        let held = candidate(summary("s1", owner: "mac-b"))
        let other = candidate(summary("s2", owner: "mac-c"))
        let changes = HydrangeaResuscitationLedger.reconcile(
            peers: [HydrangeaResuscitationPeerView(
                deviceID: "mac-b", connected: true, listed: true, sessions: [])],
            known: [held.sessionID: held, other.sessionID: other], now: now)
        #expect(changes.upserts.isEmpty)
        #expect(changes.removals == [held.sessionID])
    }

    @Test func aDisconnectedPeerChangesNothingWhetherOrNotItListed() {
        let held = candidate(summary("s1", owner: "mac-b"))
        for listed in [false, true] {
            let changes = HydrangeaResuscitationLedger.reconcile(
                peers: [HydrangeaResuscitationPeerView(
                    deviceID: "mac-b", connected: false, listed: listed, sessions: [])],
                known: [held.sessionID: held], now: now)
            #expect(changes.isEmpty)
        }
    }

    /// Canary 1042: the received-list bit was dropped on the way to the app, and gating the whole
    /// reconcile on it froze the ledger. A connected peer whose list has not arrived still adds
    /// and updates from the rows it shows (held over or live): they are its own summaries. Only
    /// removal waits for the list.
    @Test func aConnectedUnlistedPeerAddsAndUpdatesButNeverRemoves() {
        let changed = summary("s1", owner: "mac-b", lastSeq: 10)
        let held = candidate(summary("s1", owner: "mac-b", lastSeq: 4))
        let gone = candidate(summary("gone", owner: "mac-b"))
        let archived = candidate(summary("archived", owner: "mac-b"))
        let changes = HydrangeaResuscitationLedger.reconcile(
            peers: [HydrangeaResuscitationPeerView(
                deviceID: "mac-b", connected: true, listed: false,
                sessions: [
                    changed,
                    summary("s2", owner: "mac-b"),
                    summary("archived", owner: "mac-b", archived: true),
                    summary("theirs", owner: "mac-c"),
                ])],
            known: [held.sessionID: held, gone.sessionID: gone, archived.sessionID: archived],
            now: now)
        #expect(Set(changes.upserts.map(\.sessionID))
            == Set(["s1", "s2"].map(SessionID.init(rawValue:))))
        #expect(changes.upserts.first { $0.sessionID == held.sessionID }?.summary == changed)
        #expect(changes.removals.isEmpty)
        #expect(HydrangeaResuscitationLedger.removalsDeferred(peers: [
            HydrangeaResuscitationPeerView(
                deviceID: "mac-b", connected: true, listed: false, sessions: []),
            HydrangeaResuscitationPeerView(
                deviceID: "mac-c", connected: true, listed: true, sessions: []),
            HydrangeaResuscitationPeerView(
                deviceID: "mac-d", connected: false, listed: false, sessions: []),
        ]) == ["mac-b"])
    }

    /// The summary that names this host as standby must reach the ledger before the list does,
    /// or the follower never opens the lane and the owner sets it aside.
    @Test func anUnlistedPeersSummaryNamingAStandbyUpdatesTheCandidate() {
        let named = summary("s1", owner: "mac-b", standby: "mac-a")
        let held = candidate(summary("s1", owner: "mac-b"))
        let changes = HydrangeaResuscitationLedger.reconcile(
            peers: [HydrangeaResuscitationPeerView(
                deviceID: "mac-b", connected: true, listed: false, sessions: [named])],
            known: [held.sessionID: held], now: now)
        #expect(changes.upserts.map(\.summary.standbyDeviceID) == ["mac-a"])
        #expect(changes.removals.isEmpty)
    }

    @Test func aListedPeerRemovesWhatItNoLongerListsAndKeepsTheRest() {
        let kept = summary("kept", owner: "mac-b")
        let keptCandidate = candidate(kept)
        let dropped = candidate(summary("dropped", owner: "mac-b"))
        let other = candidate(summary("theirs", owner: "mac-c"))
        let changes = HydrangeaResuscitationLedger.reconcile(
            peers: [HydrangeaResuscitationPeerView(
                deviceID: "mac-b", connected: true, listed: true, sessions: [kept])],
            known: [
                keptCandidate.sessionID: keptCandidate, dropped.sessionID: dropped,
                other.sessionID: other,
            ],
            now: now)
        #expect(changes.upserts.isEmpty)
        #expect(changes.removals == [dropped.sessionID])
    }

    @Test func eligibilityNeedsACompleteMirrorAndACodeSource() {
        let c = candidate(summary("s1", owner: "mac-b", lastSeq: 10))
        func check(
            held: UInt64 = 10, epoch: UInt64? = nil, shards: Bool = true, clone: Bool = false,
            optedOut: Bool = false, of target: HydrangeaResuscitationCandidate? = nil
        ) -> HydrangeaResuscitationEligibility {
            HydrangeaResuscitationLedger.eligibility(
                of: target ?? c, heldSeq: held, mirrorRevertEpoch: epoch,
                hasShards: shards, hasCloneURL: clone, optedOut: optedOut)
        }
        #expect(check() == .eligible)
        #expect(check(shards: false, clone: true) == .eligible)
        #expect(check(held: 9) == .mirrorIncomplete(held: 9, needed: 10))
        #expect(check(shards: false) == .noCodeSource)
        #expect(check(optedOut: true) == .optedOut)

        // Revert epochs: an unrecorded mirror epoch matches only an owner that never reverted.
        let reverted = candidate(summary("s2", owner: "mac-b", lastSeq: 10, revertEpoch: 2))
        #expect(check(epoch: 2, of: reverted) == .eligible)
        #expect(check(epoch: 1, of: reverted) == .mirrorIncomplete(held: 0, needed: 10))
        let never = candidate(summary("s3", owner: "mac-b", lastSeq: 10, revertEpoch: 0))
        #expect(check(epoch: nil, of: never) == .eligible)
    }
}
