import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

/// B9 W0: a session with no standby says why, once per change; a lane that cannot open says why,
/// once; an owned session that is not served says why, once. None of it changes who is elected or
/// what is served.
@Suite(.serialized) struct HydrangeaStandbyMissVisibilityTests {
    private static let epoch = Date(timeIntervalSince1970: 1_800_000_000)
    private static let projectUUID = UUID(uuidString: "B9B9B9B9-0000-4000-8000-000000000001")!
    private static let project = ProjectDescriptor(
        projectID: ProjectID(rawValue: "proj"), name: "Project", rootCommitSHA: "root",
        normalizedRemote: nil, defaultBranch: "main")
    private static let id = SessionID(rawValue: "chat-1")
    private static let prefix = "standby: session chat-1 has no standby: "

    private static func card(
        power: HydrangeaPowerSource? = .ac, holdsProject: Bool = true
    ) -> RunnerPresence {
        RunnerPresence(
            hostName: "host", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, maxConcurrent: 8, backends: [.codex],
            projects: holdsProject ? [project] : [], canCreateProjects: true, updatedAt: epoch,
            decryptableProjectKeyGenerations: [
                HydrangeaDecryptableProjectKey(projectUUID: projectUUID, generation: 1)],
            powerSource: power)
    }

    private static func peer(
        _ id: String, power: HydrangeaPowerSource? = .ac, holdsProject: Bool = true
    ) -> HydrangeaStandbyElection.Peer {
        .init(
            deviceID: id, presence: card(power: power, holdsProject: holdsProject),
            directPath: true)
    }

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [String] = []
        func append(_ line: String) { lock.withLock { all.append(line) } }
        var lines: [String] { lock.withLock { all } }
        var misses: [String] { lines.filter { $0.hasPrefix(HydrangeaStandbyMissVisibilityTests.prefix) } }
    }

    private final class Peers: @unchecked Sendable {
        private let lock = NSLock()
        private var value: [HydrangeaStandbyElection.Peer]
        init(_ value: [HydrangeaStandbyElection.Peer]) { self.value = value }
        func set(_ next: [HydrangeaStandbyElection.Peer]) { lock.withLock { value = next } }
        var peers: [HydrangeaStandbyElection.Peer] { lock.withLock { value } }
    }

    private final class SessionsDelegate: HydrangeaConvergenceHostDelegate, @unchecked Sendable {
        let sessions: [HydrangeaStandbySession]
        init(_ sessions: [HydrangeaStandbySession]? = nil) {
            self.sessions = sessions ?? [HydrangeaStandbySession(
                sessionID: HydrangeaStandbyMissVisibilityTests.id, projectID: "proj",
                projectUUID: HydrangeaStandbyMissVisibilityTests.projectUUID)]
        }
        func convergenceProjects() async -> [HydrangeaConvergenceProject] { [] }
        func standbySessions() async -> [HydrangeaStandbySession] { sessions }
    }

    /// Whether the node has election inputs to give (it has none while it is not running).
    private final class Available: @unchecked Sendable {
        private let lock = NSLock()
        private var value = true
        func set(_ next: Bool) { lock.withLock { value = next } }
        var isOn: Bool { lock.withLock { value } }
    }

    private struct Fixture {
        let convergence: HydrangeaNodeConvergence
        let box: HydrangeaStandbyAssignments
        let log: Lines
        let peers: Peers
        let available: Available
    }

    private func fixture(
        _ initial: [HydrangeaStandbyElection.Peer], sessions: [HydrangeaStandbySession]? = nil
    ) -> Fixture {
        let clock = HydrangeaDrillVirtualClock(start: Self.epoch)
        let log = Lines()
        let peers = Peers(initial)
        let available = Available()
        let box = HydrangeaStandbyAssignments()
        var environment = HydrangeaNodeConvergenceEnvironment(
            clock: clock.nodeClock, delegate: SessionsDelegate(sessions),
            fence: HydrangeaProjectMutationFence(),
            followablePins: { _ in nil },
            applyFollowedPinObjects: { _, _ in nil },
            captureTargets: { [] },
            capture: { _ in true },
            localDeviceID: { "owner" },
            standbyDeviceID: { nil },
            connectedPeerIDs: { [] },
            coverageChanged: {},
            log: { log.append($0) })
        environment.assignments = box
        environment.electionInputs = {
            guard available.isOn else { return nil }
            return HydrangeaStandbyElectionInputs(
                policy: HydrangeaStandbyElectionPolicy(), localDeviceID: "owner",
                ownerPresence: Self.card(), pin: nil, peers: peers.peers)
        }
        return Fixture(
            convergence: HydrangeaNodeConvergence(environment: environment), box: box, log: log,
            peers: peers, available: available)
    }

    private static func session(_ id: String, project: String = "proj") -> HydrangeaStandbySession {
        HydrangeaStandbySession(
            sessionID: SessionID(rawValue: id), projectID: project, projectUUID: projectUUID)
    }

    @Test func anIneligiblePeerLogsItsMissOnceAndNotOnTheNextTick() async {
        let f = fixture([Self.peer("b-mac", power: .battery)])
        for _ in 0..<3 { await f.convergence.refreshStandby() }
        #expect(f.log.misses == [Self.prefix + "b-mac=notOnSteadyPower"])
        #expect(f.box.standbyMisses == [Self.id: ["b-mac": [.notOnSteadyPower]]])
        #expect(f.box.standbyMisses(for: Self.id)?["b-mac"] == [.notOnSteadyPower])
        #expect(f.box.standby(for: Self.id) == nil)
    }

    @Test func theLineChangesWhenTheMissSetChanges() async {
        let f = fixture([Self.peer("b-mac", power: .battery)])
        await f.convergence.refreshStandby()
        // Another miss on the same peer: misses sorted by name.
        f.peers.set([Self.peer("b-mac", power: .battery, holdsProject: false)])
        await f.convergence.refreshStandby()
        await f.convergence.refreshStandby()
        // A second peer: peers sorted by device ID.
        f.peers.set([
            Self.peer("c-mac", holdsProject: false),
            Self.peer("b-mac", power: .battery, holdsProject: false),
        ])
        await f.convergence.refreshStandby()
        // No peers at all.
        f.peers.set([])
        await f.convergence.refreshStandby()
        await f.convergence.refreshStandby()
        #expect(f.log.misses == [
            Self.prefix + "b-mac=notOnSteadyPower",
            Self.prefix + "b-mac=notOnSteadyPower,projectNotHeld",
            Self.prefix + "b-mac=notOnSteadyPower,projectNotHeld; c-mac=projectNotHeld",
            Self.prefix + "no eligible peers",
        ])
        #expect(f.box.standbyMisses == [Self.id: [:]])
    }

    @Test func gainingAStandbyClearsTheMissAndALaterLossLogsAgain() async {
        let f = fixture([Self.peer("b-mac", power: .battery)])
        await f.convergence.refreshStandby()
        f.peers.set([Self.peer("b-mac")])
        await f.convergence.refreshStandby()
        #expect(f.box.standby(for: Self.id) == "b-mac")
        #expect(f.box.standbyMisses.isEmpty)
        await f.convergence.refreshStandby()
        f.peers.set([Self.peer("b-mac", power: .battery)])
        await f.convergence.refreshStandby()
        await f.convergence.refreshStandby()
        // The same miss set twice, with a standby in between: it logs both times, once each.
        #expect(f.log.misses == [
            Self.prefix + "b-mac=notOnSteadyPower", Self.prefix + "b-mac=notOnSteadyPower",
        ])
        #expect(f.log.lines.contains("standby: session chat-1 now stands by on b-mac"))
    }

    @Test func theLineFormatNamesPeersAndMissesInSortedOrder() {
        let line = HydrangeaStandbyElector.noStandbyLine(
            Self.id, misses: ["z": [.setAside], "a": [.strained, .departing, .noDirectPath]])
        #expect(line == Self.prefix + "a=departing,noDirectPath,strained; z=setAside")
        #expect(HydrangeaStandbyElector.noStandbyLine(Self.id, misses: [:])
            == Self.prefix + "no eligible peers")
    }

    // MARK: - Lanes

    private final class KeyBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: HydrangeaLaneKey?
        func set(_ next: HydrangeaLaneKey?) { lock.withLock { value = next } }
        var key: HydrangeaLaneKey? { lock.withLock { value } }
    }

    private func lanes(
        key: KeyBox, log: Lines, delegate: LaneTestDelegate
    ) -> (HydrangeaNodeLanes, String) {
        let container = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("miss-lanes-\(UUID().uuidString)")
        let clock = HydrangeaDrillVirtualClock(start: Self.epoch)
        let environment = HydrangeaNodeLanesEnvironment(
            clock: clock.nodeClock, delegate: delegate,
            localDeviceID: { "standby-mac" },
            standbyDeviceID: { "standby-mac" },
            laneKey: { _, _ in key.key },
            root: URL(fileURLWithPath: container),
            connectedPeerIDs: { [] },
            sendFollow: { _, _ in true },
            sendAck: { _, _ in true },
            installFrameHandler: { $0 ?? 1 },
            log: { log.append($0) })
        return (HydrangeaNodeLanes(environment: environment), container)
    }

    @Test func openLogsTheMissingLaneKeyOnceUntilItChanges() async throws {
        let delegate = LaneTestDelegate()
        delegate.setCandidates([HydrangeaStandbyCandidate(
            sessionID: Self.id, ownerDeviceID: "owner-mac", ownerGeneration: 3, complete: true,
            projectUUID: Self.projectUUID, branch: "work", standbyDeviceID: "standby-mac")])
        let key = KeyBox()
        let log = Lines()
        let (service, container) = lanes(key: key, log: log, delegate: delegate)
        defer { try? FileManager.default.removeItem(atPath: container) }
        for _ in 0..<4 { await service.tick() }
        let line = "lanes: cannot follow session chat-1: no lane key (generation 3)"
        #expect(log.lines.filter { $0.hasPrefix("lanes: cannot follow") } == [line])
        #expect(await service.replica(.session(sessionID: Self.id)) == nil)
        // The key arrives: the lane opens, and no further line follows.
        key.set(HydrangeaLaneKey(projectKey: try .init(bytes: Data(repeating: 9, count: 32))))
        await service.tick()
        await service.tick()
        #expect(await service.replica(.session(sessionID: Self.id)) != nil)
        #expect(log.lines.filter { $0.hasPrefix("lanes: cannot follow") } == [line])
    }

    @Test func aSessionNotServedLogsItsReasonOncePerChange() async {
        let key = KeyBox()
        let log = Lines()
        let (service, container) = lanes(key: key, log: log, delegate: LaneTestDelegate())
        defer { try? FileManager.default.removeItem(atPath: container) }
        func notServed() -> [String] { log.lines.filter { $0.contains("not served") } }
        await service.noteSessionNotServed(Self.id, reason: "no controller")
        await service.noteSessionNotServed(Self.id, reason: "no controller")
        await service.noteSessionNotServed(Self.id, reason: "terminal")
        await service.noteSessionServable(Self.id)
        await service.noteSessionNotServed(Self.id, reason: "terminal")
        #expect(notServed() == [
            "lanes: session chat-1 not served: no controller",
            "lanes: session chat-1 not served: terminal",
            "lanes: session chat-1 not served: terminal",
        ])
    }

    @Test func aFollowerRefusedForAMissingWorktreeLogsTheSessionNotServedOnce() async {
        let key = KeyBox()
        key.set(nil)
        let log = Lines()
        let (service, container) = lanes(key: key, log: log, delegate: LaneTestDelegate())
        defer { try? FileManager.default.removeItem(atPath: container) }
        for _ in 0..<3 {
            await service.serve(
                LaneFollowRequest(subject: .session(sessionID: Self.id), role: .standby),
                from: SyncLanePeer(deviceID: "standby-mac", grantedScope: .control),
                sink: { _ in true })
        }
        #expect(log.lines.filter { $0.contains("not served") } == [
            "lanes: session chat-1 not served: not capturable (no controller, terminal, or transferring)",
        ])
    }

    // MARK: - Review fixes: grouping, clearing, the host's reason

    private static func noStandbyLines(_ log: Lines) -> [String] {
        log.lines.filter { $0.contains("no standby:") }
    }

    @Test func sessionsWithIdenticalMissesShareOneLineAndOthersKeepTheirOwn() async {
        // Seven chats the one battery Mac cannot back, and one more whose project it lacks too.
        let same = (1...7).map { Self.session("s\($0)") }
        let f = fixture(
            [Self.peer("b-mac", power: .battery)], sessions: same + [Self.session("z", project: "other")])
        for _ in 0..<3 { await f.convergence.refreshStandby() }
        #expect(Self.noStandbyLines(f.log) == [
            "standby: 7 sessions (s1, s2, s3, s4, s5, +2 more) have no standby: b-mac=notOnSteadyPower",
            "standby: session z has no standby: b-mac=notOnSteadyPower,projectNotHeld",
        ])
        // The box keeps every session's own misses; only the log groups them.
        #expect(f.box.standbyMisses.count == 8)
    }

    @Test func aSmallGroupNamesEveryIDAndLogsOnce() async {
        let f = fixture(
            [Self.peer("b-mac", power: .battery)], sessions: [Self.session("a"), Self.session("b")])
        for _ in 0..<2 { await f.convergence.refreshStandby() }
        #expect(Self.noStandbyLines(f.log) == [
            "standby: 2 sessions (a, b) have no standby: b-mac=notOnSteadyPower",
        ])
    }

    @Test func theLineFormatGroupsUpToFiveIDsThenCountsTheRest() {
        let misses: [String: [HydrangeaStandbyElection.Miss]] = ["a": [.departing]]
        let ids = (1...6).map { SessionID(rawValue: "s\($0)") }
        #expect(HydrangeaStandbyElector.noStandbyLine(Array(ids.prefix(5)), misses: misses)
            == "standby: 5 sessions (s1, s2, s3, s4, s5) have no standby: a=departing")
        #expect(HydrangeaStandbyElector.noStandbyLine(ids, misses: misses)
            == "standby: 6 sessions (s1, s2, s3, s4, s5, +1 more) have no standby: a=departing")
        #expect(HydrangeaStandbyElector.noStandbyLines([:]).isEmpty)
    }

    @Test func missesClearWhenTheNodeHasNoElectionInputsAndTheLineLogsAgainAfter() async {
        let f = fixture([Self.peer("b-mac", power: .battery)])
        await f.convergence.refreshStandby()
        #expect(!f.box.standbyMisses.isEmpty)
        f.available.set(false)
        await f.convergence.refreshStandby()
        #expect(f.box.standbyMisses.isEmpty)
        f.available.set(true)
        await f.convergence.refreshStandby()
        #expect(f.box.standbyMisses == [Self.id: ["b-mac": [.notOnSteadyPower]]])
        // The pause forgot the first line, so the same miss logs again when the election returns.
        #expect(f.log.misses == [
            Self.prefix + "b-mac=notOnSteadyPower", Self.prefix + "b-mac=notOnSteadyPower",
        ])
    }

    @Test func missesClearWhenConvergenceStops() async {
        let f = fixture([Self.peer("b-mac", power: .battery)])
        await f.convergence.refreshStandby()
        #expect(!f.box.standbyMisses.isEmpty)
        await f.convergence.stop()
        #expect(f.box.standbyMisses.isEmpty)
    }

    @Test func theHostsReasonOwnsTheLogSlotAgainstAServeRefusal() async {
        let key = KeyBox()
        let log = Lines()
        let (service, container) = lanes(key: key, log: log, delegate: LaneTestDelegate())
        defer { try? FileManager.default.removeItem(atPath: container) }
        func notServed() -> [String] { log.lines.filter { $0.contains("not served") } }
        func refuse() async {
            await service.serve(
                LaneFollowRequest(subject: .session(sessionID: Self.id), role: .standby),
                from: SyncLanePeer(deviceID: "standby-mac", grantedScope: .control),
                sink: { _ in true })
        }
        await service.noteSessionNotServed(Self.id, reason: "terminal")
        // The follower retries every 30 s: neither the refusal nor a later one writes over it.
        await refuse()
        await refuse()
        await service.noteSessionNotServed(Self.id, reason: "terminal")
        #expect(notServed() == ["lanes: session chat-1 not served: terminal"])
        // Only the host clears the slot; once it has, a refusal names itself, once.
        await service.noteSessionServable(Self.id)
        await refuse()
        await refuse()
        #expect(notServed() == [
            "lanes: session chat-1 not served: terminal",
            "lanes: session chat-1 not served: not capturable (no controller, terminal, or transferring)",
        ])
        // And the host's reason replaces the refusal's, logging once.
        await service.noteSessionNotServed(Self.id, reason: "archived")
        await service.noteSessionNotServed(Self.id, reason: "archived")
        #expect(notServed().last == "lanes: session chat-1 not served: archived")
        #expect(notServed().count == 3)
    }

    @Test func stoppingTheLanesForgetsWhatWasLoggedSoARestartLogsAgain() async {
        let key = KeyBox()
        let log = Lines()
        let (service, container) = lanes(key: key, log: log, delegate: LaneTestDelegate())
        defer { try? FileManager.default.removeItem(atPath: container) }
        await service.noteSessionNotServed(Self.id, reason: "terminal")
        await service.stop()
        await service.noteSessionNotServed(Self.id, reason: "terminal")
        #expect(log.lines.filter { $0.contains("not served") } == [
            "lanes: session chat-1 not served: terminal",
            "lanes: session chat-1 not served: terminal",
        ])
    }
}
