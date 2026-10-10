import HydrangeaCore
#if os(macOS)
import Foundation
import NucleicCore
import HydrangeaProtocol
import Testing

@testable import NucleicApp

/// The Store Viewer's "Root checkouts" disclosure: one lane per writing device, never one row per
/// stream key.
///
/// A project's root checkout is captured by every device that holds the project, and all of those
/// captures share a single `HydrangeaStreamKey` — `(project, worktreeSnapshot, nil session)`. Any
/// presentation that groups or de-duplicates by that key therefore shows one Mac's lane and
/// silently hides every other one, which is precisely the bug this grouping exists to prevent: the
/// viewer is the only place a person can see that a second device's lane exists at all.
@Suite("Hydrangea Store Viewer root lanes")
@MainActor
struct HydrangeaStoreViewerRootLanesTests {
    private let projectUUID = UUID(uuidString: "0AC0FFEE-1234-4567-89AB-CDEF01234567")!

    private func rootKey() -> HydrangeaStreamKey {
        HydrangeaStreamKey(projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: nil)
    }

    private func head(
        _ manifestID: String, writer: String?, generation: UInt64 = 1, seq: UInt64 = 1,
        keyGeneration: UInt64? = nil, stream: HydrangeaStreamKind = .worktreeSnapshot,
        sessionID: String? = nil
    ) -> HydrangeaHead {
        HydrangeaHead(
            key: HydrangeaStreamKey(
                projectUUID: projectUUID, stream: stream, sessionID: sessionID),
            manifestID: manifestID, ownerGeneration: generation, snapshotSeq: seq,
            ownerDeviceID: writer, keyGeneration: keyGeneration)
    }

    /// Two devices' root lanes carry the *same* bare stream key. They must still appear as two
    /// lanes with every head intact — a `Dictionary(uniquingKeysWith:)` or a `ForEach(id: \.key)`
    /// over these heads would drop one device entirely.
    @Test func twoWritersSharingOneBareKeyStayTwoLanes() {
        let a = head("m-a", writer: "host-A")
        let b = head("m-b", writer: "host-B")
        #expect(a.key == b.key)

        let lanes = HydrangeaViewerView.rootCheckoutLanes([a, b])
        #expect(lanes.map(\.writerDeviceID) == ["host-A", "host-B"])
        #expect(lanes.flatMap(\.heads).count == 2)
        #expect(lanes[0].heads == [a])
        #expect(lanes[1].heads == [b])
        // Distinct identities, so SwiftUI cannot collapse the two rows either.
        #expect(lanes[0].id != lanes[1].id)
    }

    /// The unattributed lane sorts last and is labelled rather than hidden: a legacy head has no
    /// writer, and dropping it would make a real stored snapshot invisible.
    @Test func theUnattributedLaneSortsLastAndIsLabelled() {
        let lanes = HydrangeaViewerView.rootCheckoutLanes([
            head("m-legacy", writer: nil),
            head("m-z", writer: "host-Z"),
            head("m-a", writer: "host-A"),
        ])
        #expect(lanes.map(\.writerDeviceID) == ["host-A", "host-Z", nil])
        #expect(lanes.last?.label == "unknown writer")
        #expect(lanes.last?.id == "writer:(unknown)")
    }

    /// Inside a lane: newest first by epoch, then by snapshot, with the manifest ID as the only
    /// tiebreak — so the ordering is total and two Macs listing the same lane agree.
    @Test func aLaneListsItsNewestHeadFirst() {
        let old = head("m-1", writer: "host-A", generation: 1, seq: 9)
        let newerEpoch = head("m-2", writer: "host-A", generation: 2, seq: 1)
        let sameEpochNewerSeq = head("m-3", writer: "host-A", generation: 1, seq: 11)
        let tie = head("m-0", writer: "host-A", generation: 1, seq: 11)

        let lanes = HydrangeaViewerView.rootCheckoutLanes([
            old, newerEpoch, sameEpochNewerSeq, tie,
        ])
        #expect(lanes.count == 1)
        #expect(lanes[0].heads.map(\.manifestID) == ["m-2", "m-0", "m-3", "m-1"])
    }

    /// Only nil-session `worktreeSnapshot` heads are root checkouts. A session snapshot belongs to
    /// the "Session snapshots" disclosure and a history head to neither.
    @Test func onlyNilSessionWorktreeHeadsAreRootCheckouts() {
        let lanes = HydrangeaViewerView.rootCheckoutLanes([
            head("m-root", writer: "host-A"),
            head("m-session", writer: "host-A", sessionID: "svc-1"),
            head("m-history", writer: "host-A", stream: .history),
        ])
        #expect(lanes.flatMap(\.heads).map(\.manifestID) == ["m-root"])
    }

    /// The row label states the whole lane coordinate a person needs to tell two devices' captures
    /// apart, and normalizes the absent key generation to 1 (which is what absent means on the
    /// wire) rather than rendering it as missing data.
    @Test func theRowLabelNamesTheWriterEpochSnapshotAndKeyGeneration() {
        let attributed = head(
            "0123456789abcdef0123", writer: "host-A", generation: 4, seq: 17)
        #expect(
            HydrangeaViewerView.rootCheckoutRowLabel(
                key: HydrangeaStoredHeadKey(head: attributed), head: attributed)
                == "host-A — epoch 4, snapshot #17, key gen 1, manifest 0123456789ab")

        let rotated = head("beefbeefbeefbeef", writer: "host-B", seq: 2, keyGeneration: 3)
        #expect(
            HydrangeaViewerView.rootCheckoutRowLabel(
                key: HydrangeaStoredHeadKey(head: rotated), head: rotated)
                == "host-B — epoch 1, snapshot #2, key gen 3, manifest beefbeefbeef")

        let legacy = head("cafecafecafecafe", writer: nil)
        #expect(
            HydrangeaViewerView.rootCheckoutRowLabel(
                key: HydrangeaStoredHeadKey(head: legacy), head: legacy)
                == "unknown writer — epoch 1, snapshot #1, key gen 1, manifest cafecafecafe")
    }
}
#endif
