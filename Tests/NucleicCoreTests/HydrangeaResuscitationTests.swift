import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaMesh
import HydrangeaNode

@testable import NucleicCore

/// B6 in the app: the summary's standby comes from the node's per-session election (the
/// "Standby Mac" pinning it), and a resuscitation's `.lane` code source goes through
/// `restoreResuscitatedLane`, with the shards behind it.
@Suite("Hydrangea warm standby (B6)", .serialized, .serializedHydrangeaNodeOverride)
@MainActor
struct HydrangeaResuscitationTests {
    @Test("the published standby is the elected one, never this Mac, a moved chat or an opted-out project")
    func publishedStandbyRule() {
        typealias Store = AppStore
        #expect(Store.publishedStandbyDeviceID(
            elected: "standby-mac", localDeviceID: "this-mac", movedAway: false) == "standby-mac")
        #expect(Store.publishedStandbyDeviceID(
            elected: nil, localDeviceID: "this-mac", movedAway: false) == nil)
        #expect(Store.publishedStandbyDeviceID(
            elected: "", localDeviceID: "this-mac", movedAway: false) == nil)
        #expect(Store.publishedStandbyDeviceID(
            elected: "this-mac", localDeviceID: "this-mac", movedAway: false) == nil)
        #expect(Store.publishedStandbyDeviceID(
            elected: "standby-mac", localDeviceID: "this-mac", movedAway: true) == nil)
        #expect(Store.publishedStandbyDeviceID(
            elected: "standby-mac", localDeviceID: "this-mac", movedAway: false,
            optedOut: true) == nil)
    }

    private static func summary(_ id: SessionID, standby: String?) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: id, projectID: "p1", projectName: "demo", backend: .claudeCode,
            status: .awaitingInput, title: "t", branch: "nucleic/t", lastSeq: 1, diffStat: nil,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            ownership: SessionOwnership(ownerDeviceID: "owner-mac", generation: 1),
            standbyDeviceID: standby)
    }

    @Test("the monitor's designated backup is the covering standby, else the one the owner named")
    func designatedBackupRule() {
        let id = SessionID(rawValue: "s")
        let named = Self.summary(id, standby: "standby-mac")
        // The evidence's answer (the named standby when it covers the session) wins.
        #expect(AppStore.designatedBackup(covering: "covering-mac", summary: named) == "covering-mac")
        // Not covering: the owner's last stamp still names who was elected.
        #expect(AppStore.designatedBackup(covering: nil, summary: named) == "standby-mac")
        #expect(AppStore.designatedBackup(covering: "", summary: named) == "standby-mac")
        // Nobody named: the policy's backup applies (nil here).
        #expect(AppStore.designatedBackup(covering: nil, summary: Self.summary(id, standby: nil)) == nil)
        #expect(AppStore.designatedBackup(covering: nil, summary: Self.summary(id, standby: "")) == nil)
    }

}

