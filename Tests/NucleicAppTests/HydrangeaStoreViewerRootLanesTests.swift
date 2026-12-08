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

}
#endif
