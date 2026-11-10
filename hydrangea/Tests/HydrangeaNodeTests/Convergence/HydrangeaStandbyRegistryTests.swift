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

    @Test func aLaneOwnerSortingLastIsPublishedThoughThreeHundredSessionsShareItsLane() {
        // 299 sharers sort below the lane owner: by ID alone, the card would drop the owner.
        let (candidates, lanes) = Self.world(ownerID: "ZZ-LANE-OWNER", sharers: 299)
        #expect(HydrangeaStandbyCoverage.normalized(lanes.covered).contains(Self.entry("ZZ-LANE-OWNER")) == false)
        var registry = HydrangeaStandbyRegistry()
        let changed = registry.update(
            isStandby: true, localDeviceID: Self.local, candidates: candidates, lanes: lanes)
        #expect(changed)
        #expect(registry.coverage.count == HydrangeaStandbyCoverage.maxEntries)
        #expect(registry.coverage.contains(Self.entry("ZZ-LANE-OWNER")))
        // What is left out is sharers only, the highest IDs, and the line says so.
        #expect(registry.droppedByCap.count == 300 - HydrangeaStandbyCoverage.maxEntries)
        #expect(registry.droppedSharers == registry.droppedByCap.count)
        #expect(registry.droppedByCap.first == Self.sid("S255"))
        #expect(registry.capLine == "standby: coverage card capped at 256, dropped 44 sharers")
        // The card the owner decodes keeps every entry the registry chose.
        #expect(HydrangeaStandbyCoverage.normalized(registry.coverage) == registry.coverage)
        // Unchanged inputs: no change, and the same cap.
        let changedAgain = registry.update(
            isStandby: true, localDeviceID: Self.local, candidates: candidates, lanes: lanes)
        #expect(!changedAgain)
        #expect(registry.droppedByCap.count == 44)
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

    @Test func theStandbyLogsTheCapOncePerChange() async {
        final class Lines: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: [String] = []
            func add(_ line: String) { lock.withLock { stored.append(line) } }
            var all: [String] { lock.withLock { stored } }
        }
        let (candidates, lanes) = Self.world(ownerID: "ZZ-LANE-OWNER", sharers: 299)
        let delegate = LaneTestDelegate()
        delegate.setCandidates(candidates)
        let lines = Lines()
        let held = LaneCoverageBox(lanes)
        var environment = HydrangeaNodeConvergenceEnvironment(
            clock: HydrangeaDrillVirtualClock(start: Date(timeIntervalSince1970: 1_800_000_000)).nodeClock,
            delegate: delegate, fence: HydrangeaProjectMutationFence(),
            followablePins: { _ in nil }, applyFollowedPinObjects: { _, _ in nil },
            captureTargets: { [] }, capture: { _ in true }, localDeviceID: { Self.local },
            standbyDeviceID: { nil }, connectedPeerIDs: { [] }, coverageChanged: {},
            log: { lines.add($0) })
        environment.laneCoverage = { held.value }
        let convergence = HydrangeaNodeConvergence(environment: environment)
        await convergence.refreshStandby()
        await convergence.refreshStandby()
        #expect(await convergence.standbyCoverage.contains(Self.entry("ZZ-LANE-OWNER")))
        #expect(lines.all.filter { $0.hasPrefix("standby: coverage card capped") }
            == ["standby: coverage card capped at 256, dropped 44 sharers"])
        // Under the bound again: nothing more is logged.
        held.value = Self.world(ownerID: "ZZ-LANE-OWNER", sharers: 10).lanes
        await convergence.refreshStandby()
        #expect(lines.all.filter { $0.hasPrefix("standby: coverage card capped") }.count == 1)
    }
}

/// The lanes' coverage state a test hands the convergence actor, changeable between passes.
private final class LaneCoverageBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: HydrangeaLaneCoverageState
    init(_ value: HydrangeaLaneCoverageState) { stored = value }
    var value: HydrangeaLaneCoverageState {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Canary 1039 (atlas, 15:40:49): seven lane owners and 28 sharers were published when
/// CAAF084B's first reset applied and its 288 sharers became covered with it, all at once. The
/// lanes' list (`HydrangeaStandbyRegistry.uncapped`, what `HydrangeaNodeLanes.laneCoverage` now
/// returns) carries every one of them, so the ranking, not the session ID, decides the cut.
extension HydrangeaStandbyRegistryTests {
    @Test func aLaneOwnerCoveredWithItsSharersAfterACardWasPublishedTakesItsPlaceUnderTheCap() {
        let early = (0..<30).map { String(format: "S%03d", $0) }
        let late = (0..<300).map { String(format: "T%03d", $0) }
        var candidates = [Self.candidate("A-EARLY-OWNER", standby: Self.local)]
        candidates += early.map { Self.candidate($0, standby: nil) }
        var registry = HydrangeaStandbyRegistry()
        let first = ["A-EARLY-OWNER"] + early
        _ = registry.update(
            isStandby: true, localDeviceID: Self.local, candidates: candidates,
            lanes: HydrangeaLaneCoverageState(
                covered: HydrangeaStandbyRegistry.uncapped(first.map(Self.entry)),
                held: Set(first.map(Self.sid)), shared: Set(early.map(Self.sid))))
        #expect(registry.coverage.count == 31)
        #expect(registry.capLine == nil)
        // The lane owner sorting last comes in with 300 sharers of its own, in one pass.
        candidates.append(Self.candidate("ZZ-LATE-OWNER", standby: Self.local))
        candidates += late.map { Self.candidate($0, standby: nil) }
        let all = first + ["ZZ-LATE-OWNER"] + late
        let changed = registry.update(
            isStandby: true, localDeviceID: Self.local, candidates: candidates,
            lanes: HydrangeaLaneCoverageState(
                covered: HydrangeaStandbyRegistry.uncapped(all.map(Self.entry)),
                held: Set(all.map(Self.sid)), shared: Set((early + late).map(Self.sid))))
        #expect(changed)
        #expect(registry.coverage.count == HydrangeaStandbyCoverage.maxEntries)
        #expect(registry.coverage.contains(Self.entry("A-EARLY-OWNER")))
        #expect(registry.coverage.contains(Self.entry("ZZ-LATE-OWNER")))
        // 332 covered, 256 published: the 76 highest sharers go, and the line counts them all.
        #expect(registry.droppedByCap.count == 76)
        #expect(registry.droppedSharers == 76)
        #expect(registry.droppedByCap.first == Self.sid("T224"))
        #expect(registry.capLine == "standby: coverage card capped at 256, dropped 76 sharers")
    }
}
