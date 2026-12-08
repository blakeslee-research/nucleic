import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaNode

/// Canary 1037 (atlas, CAAF084B): a presence card carries at most
/// `HydrangeaStandbyCoverage.maxEntries` coverage entries, and `normalized` keeps the lowest
/// session IDs. Atlas followed 7 lanes carrying 323 sessions; 255 of the sharers' IDs and four
/// lane owners sorted below CAAF084B, so its own entry never reached the owner, whose election
/// set atlas aside at every grace. The registry now ranks lane owners first under the bound.
@Suite struct HydrangeaStandbyRegistryTests {
    private static let owner = "owner-mac"
    private static let local = "atlas"

    private static func sid(_ raw: String) -> SessionID { SessionID(rawValue: raw) }

    private static func candidate(_ id: String, standby: String?) -> HydrangeaStandbyCandidate {
        HydrangeaStandbyCandidate(
            sessionID: sid(id), ownerDeviceID: owner, ownerGeneration: 1, complete: true,
            standbyDeviceID: standby)
    }

    private static func entry(_ id: String) -> HydrangeaStandbyCoverage {
        HydrangeaStandbyCoverage(sessionID: sid(id), ownerDeviceID: owner, ownerGeneration: 1)
    }

    /// A lane owner `ownerID` this host was elected for, `pinned` lane owners it covers by its
    /// "Standby Mac" alone, and `sharers` sessions riding the elected owner's lane.
    private static func world(
        ownerID: String, pinned: [String] = [], sharers: Int
    ) -> (candidates: [HydrangeaStandbyCandidate], lanes: HydrangeaLaneCoverageState) {
        let shared = (0..<sharers).map { String(format: "S%03d", $0) }
        var candidates = [candidate(ownerID, standby: local)]
        candidates += pinned.map { candidate($0, standby: nil) }
        candidates += shared.map { candidate($0, standby: nil) }
        let all = [ownerID] + pinned + shared
        return (candidates, HydrangeaLaneCoverageState(
            covered: all.map(entry), held: Set(all.map(sid)), shared: Set(shared.map(sid))))
    }

    @Test func electedLaneOwnersComeFirstThenPinnedOnesThenSharers() {
        let (candidates, lanes) = Self.world(
            ownerID: "ZZ-ELECTED", pinned: ["ZY-PINNED"], sharers: 300)
        var registry = HydrangeaStandbyRegistry()
        _ = registry.update(
            isStandby: true, localDeviceID: Self.local, candidates: candidates, lanes: lanes)
        let ids = Set(registry.coverage.map(\.sessionID))
        #expect(ids.contains(Self.sid("ZZ-ELECTED")))
        #expect(ids.contains(Self.sid("ZY-PINNED")))
        #expect(registry.coverage.count == 256)
        #expect(registry.droppedByCap.count == 46)
        #expect(registry.droppedSharers == 46)
        // Under the bound nothing is dropped, and no line is due.
        let (few, small) = Self.world(ownerID: "ZZ-ELECTED", sharers: 10)
        var under = HydrangeaStandbyRegistry()
        _ = under.update(isStandby: true, localDeviceID: Self.local, candidates: few, lanes: small)
        #expect(under.coverage.count == 11)
        #expect(under.droppedByCap.isEmpty)
        #expect(under.capLine == nil)
    }

}

/// Canary 1039 (atlas, 15:40:49): seven lane owners and 28 sharers were published when
/// CAAF084B's first reset applied and its 288 sharers became covered with it, all at once. The
/// lanes' list (`HydrangeaStandbyRegistry.uncapped`, what `HydrangeaNodeLanes.laneCoverage` now
/// returns) carries every one of them, so the ranking, not the session ID, decides the cut.
