import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaNode

private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

/// Canary 1039 (atlas standing by for the host's 8 worktree lanes, 324 sessions; CAAF084B, the
/// live chat, carries 288 of them): atlas logged `covering session CAAF084B... gen=1`, yet the
/// host set it aside every grace for 71 minutes while the other seven lane owners matched. The
/// lanes' coverage list (`HydrangeaNodeLanes.laneCoverage`) was cut by
/// `HydrangeaStandbyCoverage.normalized` to the 256 lowest session IDs before the registry's
/// ranking (lane owners before sharers, 1038) ever saw it; CAAF084B sorted past the 256th, so it
/// never reached the card, and the registry's cap line counted only the 9 it dropped itself. These
/// tests carry atlas's shape the whole way: the lanes' list, the registry, the presence card
/// through its wire encoding, and the owner's match and election.
@Suite struct HydrangeaStandbyCoverageMatchTests {
    private static let owner = "d16b532cbe988d3288ad940d68d7743f9987da2409bfc5b025d2ac6222d48ade"
    private static let atlas = "291d146de2c6b424cf3842620d31a86ead04938e0ff69113448da27f256f58df"
    private static let projectUUID = UUID(uuidString: "39E59D6F-C09B-4C55-A518-A4DE26EF8313")!
    private static let project = ProjectDescriptor(
        projectID: ProjectID(rawValue: "proj"), name: "nucleic", rootCommitSHA: "root",
        normalizedRemote: nil, defaultBranch: "dev")
    private static let chat = SessionID(rawValue: "CAAF084B-D7AF-42F7-8EDF-3B6F45698DA9")
    /// Atlas's eight lane owners on the 1039 launch; CAAF084B sorts last of them.
    private static let laneOwners = [
        "0DF65D06-2D0D-41E9-99C0-972C3B7361D1", "20BA640D-20BB-4570-B8AB-287D9870F973",
        "2A4FA751-6E91-4A62-939D-3B3FF78D5633", "3163A490-4DC1-4A3E-8F69-654C5485F5DD",
        "65C4160F-F441-4E43-AE7A-CB303CD575B5", "67D4BAE6-3B38-4475-8675-DB0272FD1A58",
        "AD364AE2-0031-476C-86B1-9F8D6EBA8984", chat.rawValue,
    ].map { SessionID(rawValue: $0) }
    /// 316 sharers, their IDs spread evenly over the UUID space as random ones are.
    private static let sharers: [SessionID] = (0..<316).map { index in
        let high = UInt32((UInt64(index) << 32) / 316)
        return SessionID(rawValue: String(format: "%08X-0000-4000-8000-%012X", high, index))
    }

    private static func entry(_ id: SessionID) -> HydrangeaStandbyCoverage {
        HydrangeaStandbyCoverage(sessionID: id, ownerDeviceID: owner, ownerGeneration: 1)
    }

    /// What atlas's ledger offers: every lane owner names atlas, every sharer names none.
    private static var candidates: [HydrangeaStandbyCandidate] {
        laneOwners.map {
            HydrangeaStandbyCandidate(
                sessionID: $0, ownerDeviceID: owner, ownerGeneration: 1, complete: true,
                standbyDeviceID: atlas)
        } + sharers.map {
            HydrangeaStandbyCandidate(
                sessionID: $0, ownerDeviceID: owner, ownerGeneration: 1, complete: true)
        }
    }

    /// Every lane's first reset applied: one entry per session, as the lanes collect them.
    private static var rawLaneEntries: [HydrangeaStandbyCoverage] {
        (laneOwners + sharers).map(entry)
    }

    /// The registry fed `covered` as the lanes' list, as atlas's convergence pass does.
    private static func registry(covered: [HydrangeaStandbyCoverage]) -> HydrangeaStandbyRegistry {
        var registry = HydrangeaStandbyRegistry()
        _ = registry.update(
            isStandby: true, localDeviceID: atlas, candidates: candidates,
            lanes: HydrangeaLaneCoverageState(
                covered: covered, held: Set(laneOwners + sharers), shared: Set(sharers)))
        return registry
    }

    /// Atlas's card as the node publishes it (coverage applied last, `withStandbyCoverage`),
    /// encoded for the cast and decoded on the owner.
    private static func cardOnTheOwner(_ coverage: [HydrangeaStandbyCoverage]) throws -> RunnerPresence {
        let composed = RunnerPresence(
            hostName: "atlas", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, maxConcurrent: 8, backends: [.codex], projects: [project],
            canCreateProjects: true, updatedAt: epoch,
            decryptableProjectKeyGenerations: [
                HydrangeaDecryptableProjectKey(projectUUID: projectUUID, generation: 1),
            ],
            powerSource: .ac, alwaysOn: true)
        let card = coverage.isEmpty ? composed : composed.withStandbyCoverage(coverage)
        let payload = try #require(card.encodedCastPayload())
        // The runner-presence channel's publish guard (`publishCast` drops a larger payload).
        #expect(payload.count <= CastChannelRegistry.policy(for: MeshCastChannel.runnerPresence).maxPayloadBytes)
        return try CBORDecoder().decode(RunnerPresence.self, from: payload)
    }

    private static var session: HydrangeaStandbySession {
        HydrangeaStandbySession(sessionID: chat, projectID: "proj", projectUUID: projectUUID)
    }

    private static func inputs(_ card: RunnerPresence) -> HydrangeaStandbyElectionInputs {
        HydrangeaStandbyElectionInputs(
            policy: .init(coverageGraceSeconds: 120, setAsideSeconds: 600),
            localDeviceID: owner, ownerPresence: nil, pin: nil,
            peers: [.init(deviceID: atlas, presence: card, directPath: true, rttMilliseconds: 4)])
    }

    @Test func theLanesListCutToTheLowestIDsLosesTheLastSortingLaneOwnerOnTheOwner() throws {
        // The 1039 shape: CAAF084B sorts past the 256 lowest IDs of the 324.
        let below = Self.rawLaneEntries.filter { $0.sessionID.rawValue < Self.chat.rawValue }.count
        #expect(below >= HydrangeaStandbyCoverage.maxEntries)
        // Before the fix the lanes handed the registry `normalized(...)`: already cut.
        let cut = HydrangeaStandbyCoverage.normalized(Self.rawLaneEntries)
        #expect(!cut.contains(Self.entry(Self.chat)))
        let registry = Self.registry(covered: cut)
        #expect(!registry.coverage.contains(Self.entry(Self.chat)))
        // ... and the cap line said nothing of what the lanes cut.
        #expect(registry.capLine == nil)
        let card = try Self.cardOnTheOwner(registry.coverage)
        #expect(card.standbyCoverage.count == 256)
        // The owner's match fails for CAAF084B, and holds for the other seven lane owners.
        #expect(!HydrangeaStandbyEvidence.covers(
            card.standbyCoverage, sessionID: Self.chat, ownerDeviceID: Self.owner, generation: 1))
        for id in Self.laneOwners where id != Self.chat {
            #expect(HydrangeaStandbyEvidence.covers(
                card.standbyCoverage, sessionID: id, ownerDeviceID: Self.owner, generation: 1),
                "\(id.rawValue)")
        }
        // The owner's elector sets atlas aside at the grace, and its line now says why.
        var elector = HydrangeaStandbyElector()
        #expect(elector.run(sessions: [Self.session], inputs: Self.inputs(card), now: epoch)[Self.chat]
            == Self.atlas)
        _ = elector.run(sessions: [Self.session], inputs: Self.inputs(card), now: epoch + 120)
        #expect(elector.setAsideCount == 1)
        let aside = elector.notices.first { $0.key.hasPrefix("aside|") }?.line ?? ""
        #expect(aside.contains("peer card: 256 coverage entries, session absent, card age 120 s"), "\(aside)")
    }

    @Test func theUncappedLanesListKeepsEveryLaneOwnerThroughTheCardToTheOwnersElection() throws {
        // What `HydrangeaNodeLanes.laneCoverage` returns now: sorted, unique, every entry.
        let covered = HydrangeaStandbyRegistry.uncapped(Self.rawLaneEntries)
        #expect(covered.count == 324)
        let registry = Self.registry(covered: covered)
        #expect(registry.coverage.count == HydrangeaStandbyCoverage.maxEntries)
        for id in Self.laneOwners {
            #expect(registry.coverage.contains(Self.entry(id)), "\(id.rawValue)")
        }
        // The true count left out, all sharers.
        #expect(registry.droppedByCap.count == 68)
        #expect(registry.droppedSharers == 68)
        #expect(registry.capLine == "standby: coverage card capped at 256, dropped 68 sharers")
        // Through the card's normalization, its wire encoding and the owner's decode.
        let card = try Self.cardOnTheOwner(registry.coverage)
        #expect(card.standbyCoverage == registry.coverage)
        for id in Self.laneOwners {
            #expect(HydrangeaStandbyEvidence.covers(
                card.standbyCoverage, sessionID: id, ownerDeviceID: Self.owner, generation: 1),
                "\(id.rawValue)")
        }
        // The owner's elector: atlas covers CAAF084B, so it is never set aside.
        var elector = HydrangeaStandbyElector()
        for pass in [0.0, 120, 240, 1200] {
            #expect(elector.run(sessions: [Self.session], inputs: Self.inputs(card), now: epoch + pass)[Self.chat]
                == Self.atlas, "pass at \(Int(pass)) s")
            #expect(!elector.notices.contains { $0.key.hasPrefix("aside|") })
        }
        #expect(elector.setAsideCount == 0)
    }

    @Test func theUncappedListIsSortedUniqueAndDropsEmptyOwners() {
        let a = SessionID(rawValue: "a"), b = SessionID(rawValue: "b")
        let list = HydrangeaStandbyRegistry.uncapped([
            HydrangeaStandbyCoverage(sessionID: b, ownerDeviceID: "o", ownerGeneration: 2),
            HydrangeaStandbyCoverage(sessionID: a, ownerDeviceID: "", ownerGeneration: 1),
            HydrangeaStandbyCoverage(sessionID: b, ownerDeviceID: "o", ownerGeneration: 1),
            HydrangeaStandbyCoverage(sessionID: a, ownerDeviceID: "o", ownerGeneration: 1),
        ])
        // One per session, the first after sorting (the lower generation), as `normalized` keeps.
        #expect(list == [
            HydrangeaStandbyCoverage(sessionID: a, ownerDeviceID: "o", ownerGeneration: 1),
            HydrangeaStandbyCoverage(sessionID: b, ownerDeviceID: "o", ownerGeneration: 1),
        ])
        // And never capped: 300 entries stay 300.
        let many = (0..<300).map {
            HydrangeaStandbyCoverage(
                sessionID: SessionID(rawValue: String(format: "S%03d", $0)), ownerDeviceID: "o",
                ownerGeneration: 1)
        }
        #expect(HydrangeaStandbyRegistry.uncapped(many.reversed()) == many)
    }
}
