import Foundation
import HydrangeaProtocol
import HydrangeaContinuity

@testable import HydrangeaNode

// The node runner (docs/AGENT_EVACUATION.md R19.4, runner 2): it plays a scenario file on a fake
// mesh, in one process, on virtual time. Each host in the mesh is built from the node's real
// resuscitation parts: its own `HydrangeaSessionFence` over a compare-and-set ownership store,
// the `HydrangeaResuscitationLedger`, the `HydrangeaRelayPresenceProbe` (against a fake relay),
// and a `HydrangeaDrillController` for its fault points and simulated conditions. The runner owns
// the network: which hosts are running, frozen or crashed, which links are cut, and what the
// relay sees. Every timer reads one `HydrangeaDrillVirtualClock` (R19.4, one clock).
//
// The production monitor and resuscitator drive automaticFailover and the sub-second tier (B4).
// Explicit test policies remain only for unsafe counterexamples. The runner also has
// `hostConditions` (B1): each host's real condition, an AC desktop-class
// reading, goes through the real `HydrangeaSimulatedConditionSource`, and the card it yields is
// built with the real `RunnerPresence.overlaying` and judged with the real scorer. Explicit
// evacuation (`manualEvacuation`, B1 D1): the `.evacuate` step runs a real `HydrangeaNode`'s
// planner and sweep for that host, over the fake mesh's presence and a fake 2PC that consults the
// `cutAt`, `refugeRefuses` and `refugeDeparts` fault points and moves ownership at commit.

/// One host's session rows, reduced to their stamps, with the compare-and-set a real store must
/// provide (the contract `HydrangeaSessionOwnershipPersistence` documents).
actor DrillOwnershipStore: HydrangeaSessionOwnershipPersistence {
    private var stamps: [SessionID: SessionOwnership] = [:]
    private var movedTo: [SessionID: String] = [:]
    private let localDeviceID: String?

    init(localDeviceID: String? = nil) { self.localDeviceID = localDeviceID }

    func seed(_ id: SessionID, _ stamp: SessionOwnership) { stamps[id] = stamp }

    func sessionOwnership(id: SessionID) async throws -> SessionOwnership? { stamps[id] }

    func claimSession(
        id: SessionID, _ claim: SessionOwnership, at: Date
    ) async throws -> SessionOwnership? {
        guard let current = stamps[id] else { return nil }
        if claim.outranks(current) {
            stamps[id] = claim
            if current.ownerDeviceID == localDeviceID, claim.ownerDeviceID != localDeviceID {
                movedTo[id] = claim.ownerDeviceID
            }
        }
        return stamps[id]
    }

    func snapshot() -> [SessionID: SessionOwnership] { stamps }
    func tombstone(_ id: SessionID) -> String? { movedTo[id] }

    func activate(_ id: SessionID, expected: SessionOwnership, claim: SessionOwnership) -> Bool {
        guard expected.generation < UInt64.max, claim.generation == expected.generation + 1,
              stamps[id] == nil || stamps[id] == expected else { return false }
        stamps[id] = claim
        return true
    }
}

/// The fake relay's room socket: one presence broadcast, then silence.
final class DrillRelayRoomSocket: RelayRoomSocket, @unchecked Sendable {
    private let stream: AsyncStream<RelayWebSocket.Message>
    private let continuation: AsyncStream<RelayWebSocket.Message>.Continuation

    init(hostPresent: Bool) {
        (stream, continuation) = AsyncStream.makeStream()
        let role = hostPresent ? "host" : "client"
        continuation.yield(.text(#"{"t":"presence","peers":[{"deviceId":"d","role":"\#(role)"}]}"#))
    }

    func messages() -> AsyncStream<RelayWebSocket.Message> { stream }
    func send(_ data: Data) {}
    func close() { continuation.finish() }
}

struct DrillRelayUnreachable: Error {}

enum DrillHostState: String, Sendable {
    case running
    case frozen
    case crashed
}

/// One host on the fake mesh. Only the runner's task touches it.
final class DrillFakeHost {
    let role: String
    let deviceID: String
    let isRefuge: Bool
    let ownership = DrillOwnershipStore()
    let fence: HydrangeaSessionFence
    let drills: HydrangeaDrillController
    var state = DrillHostState.running
    /// Roles (and `relay`) this host cannot reach.
    var partitionedFrom: Set<String> = []
    var candidates: [SessionID: HydrangeaResuscitationCandidate] = [:]
    /// Peer device ID → the last tick a heartbeat got through.
    var lastContact: [String: Date] = [:]
    var lastRelayContact: Date
    var linkedPeers: Set<String> = []
    var confirmedGone: Set<String> = []
    var reachable = true
    var recordedTransition: HydrangeaDrillConditionOverlay.PendingTransition?
    /// The host's real condition (R19.2 wraps it): on AC, with a full battery and an open lid.
    let realCondition = HydrangeaPushedHostConditionSource(
        HydrangeaHostCondition(power: .ac, batteryPercent: 100, lid: .open))
    let conditions: HydrangeaSimulatedConditionSource
    let resuscitation: DrillResuscitationPorts
    let monitor: HydrangeaResuscitationMonitor
    let resuscitationRoot: URL
    /// The presence card this host last published; peers keep it while the host is down.
    var presence: RunnerPresence?

    init(role: String, isRefuge: Bool, clock: HydrangeaDrillVirtualClock,
         subSecond: HydrangeaSubSecondParameters = .init()) {
        self.role = role
        self.deviceID = "drill-host-\(role)"
        self.isRefuge = isRefuge
        self.fence = HydrangeaSessionFence(
            localDeviceID: deviceID, persistence: ownership, now: { clock.now() })
        self.drills = HydrangeaDrillController(
            options: HydrangeaNode.DrillOptions(), clock: clock.nodeClock)
        self.conditions = HydrangeaSimulatedConditionSource(
            wrapping: realCondition, controller: drills, clock: clock.nodeClock)
        self.lastRelayContact = clock.now()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("drill-rescue-\(UUID().uuidString)")
        self.resuscitationRoot = root
        let ports = DrillResuscitationPorts(root: root, deviceID: deviceID, ownership: ownership)
        self.resuscitation = ports
        self.monitor = HydrangeaResuscitationMonitor(
            localDeviceID: deviceID, clock: clock.nodeClock,
            policy: .init(automaticProjectIDs: ["drill-project"]),
            environment: .init(observations: { await ports.snapshot() }, probe: { await ports.probe($0) }),
            resuscitator: ports.resuscitator(clock: clock.nodeClock), activation: ports,
            subSecond: HydrangeaSubSecondDetection(parameters: subSecond, source: ports), drills: drills)
    }
}

/// A host's view of the mesh at one tick, as a failover policy sees it.
struct DrillHostView {
    struct Session {
        let id: SessionID
        let name: String
        /// The owner this host has stored for the session.
        let storedOwner: String
        /// The session is in this host's candidate ledger.
        let isCandidate: Bool
    }

    let role: String
    let deviceID: String
    let isRefuge: Bool
    let now: Date
    let sessions: [Session]
    let linkedPeers: Set<String>
    let refugeDeviceIDs: [String]
    /// Owners the manual confirmation gate confirms gone from this host's side this tick.
    let confirmedGone: Set<String>
    let lastContact: [String: Date]
    /// Peer device ID → the direct path to it.
    let directPaths: [String: HydrangeaDrillScenario.DirectPath]
    /// Device ID → simulated `power` value, where a drill sets one.
    let simulatedPower: [String: String]
}

/// Test overrides for unsafe counterexamples only.
protocol DrillFailoverPolicy {
    var capabilities: Set<HydrangeaDrillCapability> { get }
    func claims(_ view: DrillHostView) -> [SessionID]
}

struct DrillRunOptions {
    /// How long the relay keeps reporting a silent host's socket as present (its ping timeout).
    var relayLingerSeconds: Double = 30
    /// Scenario time the runner keeps ticking after the drill ends, before judging.
    var settleSeconds: Double = 5
    var policy: (any DrillFailoverPolicy)?
    /// Thresholds the production sub-second tier runs with; tests lower the miss tolerance to
    /// build an over-eager detector out of the real code.
    var subSecond = HydrangeaSubSecondParameters()
}

final class HydrangeaDrillNodeRunner {
    static let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    private struct Claim {
        let at: Double
        let role: String
        let session: SessionID
        let stamp: SessionOwnership
        let ownerWasRunning: Bool
        let ownerSimulating: Bool
    }

    let scenario: HydrangeaDrillScenario
    let options: DrillRunOptions
    let drillID = HydrangeaDrillID.generate()
    let clock = HydrangeaDrillVirtualClock(start: HydrangeaDrillNodeRunner.epoch)
    private let tickSeconds: Double
    private let expiryScenarioSeconds: Double
    private var hosts: [DrillFakeHost] = []
    private var byRole: [String: DrillFakeHost] = [:]
    private var byDevice: [String: DrillFakeHost] = [:]
    /// Workload name → drill session ID, in workload order.
    private(set) var sessions: [(name: String, id: SessionID)] = []
    private var events: [HydrangeaDrillReport.Event] = []
    private var claims: [Claim] = []
    private var ownershipViolations: [(session: SessionID, detail: String)] = []
    private var returns: [String: [String?]] = [:]
    private var scheduledCrashes: [(at: Double, role: String)] = []
    private var faultTimes: [(at: Double, role: String)] = []
    private var knownPower: [String: String] = [:]
    /// Role → every card it published, with when.
    private var presenceHistory: [String: [(at: Double, card: RunnerPresence)]] = [:]
    /// Role → when the first condition step aimed at it was applied.
    private var firstConditionAt: [String: Double] = [:]
    /// Role → ticks at which some peer would have dispatched to it or chosen it as a refuge. Only
    /// roles a `noDispatchTo` expectation names are watched.
    private var dispatchableAt: [String: [Double]] = [:]
    private var lastDispatchable: [String: Bool] = [:]
    private var drillEndedAt: Double?
    /// Session → the host whose evacuation covered it, and how it ended (`manualEvacuation`).
    private var evacuationOutcomes: [SessionID: (role: String, outcome: HydrangeaEvacuationOutcome)] = [:]
    /// Role → the real node that runs that host's evacuations, built on its first `.evacuate`.
    private var evacuationNodes: [String: (node: HydrangeaNode, delegate: ScriptedEvacuationDelegate)] = [:]
    /// Automatic triggers (`evacuation`, B3): the last condition each host's table saw, the level
    /// last reported, and the bridges already recorded.
    private var lastTriggerCondition: [String: HydrangeaHostCondition] = [:]
    private var lastTriggerLevel: [String: HydrangeaEvacuationTriggerLevel] = [:]
    private var recordedBridges: Set<HydrangeaEvacuationID> = []
    /// Each owner's standby election (B6), kept across ticks so an incumbent stays.
    private var electors: [String: HydrangeaStandbyElector] = [:]

    static let drillProject = ProjectDescriptor(
        projectID: ProjectID(rawValue: "drill-project"), name: "Drill",
        rootCommitSHA: "drill-root", normalizedRemote: nil, defaultBranch: "main")

    /// Refuses a scenario that names a real session (I1) or has no expiry (I4), among others.
    init(scenario: HydrangeaDrillScenario, options: DrillRunOptions = DrillRunOptions()) throws {
        try scenario.validate()
        self.scenario = scenario
        self.options = options
        let lowLatency = (scenario.roles.directPaths ?? []).contains {
            $0.medium == .wired || $0.medium == .lan
        }
        self.tickSeconds = lowLatency ? 0.1 : 1
        self.expiryScenarioSeconds = (scenario.expirySeconds ?? 0) * scenario.timeScale
        let refuges = Set(scenario.roles.refuges)
        for role in scenario.roles.hosts {
            let host = DrillFakeHost(
                role: role, isRefuge: refuges.contains(role), clock: clock,
                subSecond: options.subSecond)
            hosts.append(host)
            byRole[role] = host
            byDevice[host.deviceID] = host
        }
        sessions = scenario.workload.map {
            ($0.name, HydrangeaDrillSessionNaming.sessionID(drill: drillID, workload: $0.name))
        }
    }

    static func run(
        _ scenario: HydrangeaDrillScenario, options: DrillRunOptions = DrillRunOptions()
    ) async throws -> HydrangeaDrillReport {
        try await HydrangeaDrillNodeRunner(scenario: scenario, options: options).run()
    }

    var capabilities: Set<HydrangeaDrillCapability> {
        (options.policy?.capabilities ?? [.automaticFailover, .subSecondDetection])
            .union([.hostConditions, .manualEvacuation, .evacuation, .processCrash])
    }

    private var elapsed: Double { clock.now().timeIntervalSince(Self.epoch) }

    private var subject: DrillFakeHost { byRole[scenario.roles.subject]! }

    func run() async throws -> HydrangeaDrillReport {
        defer {
            for host in hosts { try? FileManager.default.removeItem(at: host.resuscitationRoot) }
        }
        for host in hosts {
            try host.drills.start(
                id: drillID, scenarioName: scenario.name, expirySeconds: expiryScenarioSeconds)
        }
        record(nil, "drillStarted", "\(hosts.count) hosts, expiry \(expiryScenarioSeconds)s")
        if let phone = scenario.roles.phone {
            record(phone, "phoneNotSimulated", "the node runner plays no phone")
        }
        let baseline = SessionOwnership.baseline(ownerDeviceID: subject.deviceID)
        for session in sessions {
            for host in hosts { await host.ownership.seed(session.id, baseline) }
        }
        record(subject.role, "workloadCreated", sessions.map(\.name).joined(separator: ","))
        await seedQualifiedHistory()
        try await tick()

        let end = min(scenario.durationSeconds, expiryScenarioSeconds)
        for step in scenario.timeline where step.at <= end {
            try await advance(to: step.at)
            try await apply(step)
        }
        try await advance(to: end)
        let endedBy: HydrangeaDrillReport.EndedBy =
            scenario.durationSeconds > expiryScenarioSeconds ? .expired : .completed
        endDrill(endedBy)
        try await advance(to: elapsed + options.settleSeconds)

        var results: [HydrangeaDrillReport.ExpectationResult] = []
        for expectation in scenario.expectations.safety {
            results.append(.init(
                set: .safety, expectation: expectation,
                outcome: await evaluate(expectation, set: .safety)))
        }
        for expectation in scenario.expectations.liveness {
            results.append(.init(
                set: .liveness, expectation: expectation,
                outcome: await evaluate(expectation, set: .liveness)))
        }
        return HydrangeaDrillReport(
            drillID: drillID, scenario: scenario.name, runner: .node, endedBy: endedBy,
            capabilities: capabilities.sorted(), results: results, events: events)
    }

    // MARK: Time

    private func advance(to target: Double) async throws {
        while target - elapsed > tickSeconds / 2 {
            clock.advance(by: .milliseconds(Int64((tickSeconds * 1000).rounded())))
            for crash in scheduledCrashes where crash.at <= elapsed + 1e-9 {
                crashHost(byRole[crash.role]!, detail: "the sigterm grace period ran out")
            }
            scheduledCrashes.removeAll { $0.at <= elapsed + 1e-9 }
            try await tick()
        }
    }

    // MARK: Heartbeats

    private func isDirect(_ path: HydrangeaDrillScenario.DirectPath) -> Bool {
        path.medium != .internet
    }

    /// A scenario that declares a direct path says its standby "holds a qualifying path": the
    /// drill starts with a full qualification window of healthy heartbeats behind it, both ends
    /// on AC (their real condition), so the tier is armed from t=0 without minutes of dead air.
    private func seedQualifiedHistory() async {
        let parameters = options.subSecond
        let count = Int((parameters.qualificationWindowSeconds / parameters.interval).rounded())
        for host in hosts {
            var evidence: [HydrangeaPathEvidence] = []
            for (deviceID, path) in directPaths(of: host).sorted(by: { $0.key < $1.key })
            where isDirect(path) {
                let samples = (1...max(count, 1)).map { step in
                    HydrangeaHeartbeatSample(
                        at: Self.epoch.addingTimeInterval(-Double(step) * parameters.interval),
                        rttMilliseconds: Self.simulatedRTT(path, step: step))
                }
                evidence.append(HydrangeaPathEvidence(
                    peerDeviceID: deviceID, samples: samples.reversed(),
                    localPower: .ac, peerPower: .ac))
            }
            await host.resuscitation.enqueue(evidence)
        }
    }

    /// The path's round trip, alternating around its mean by its jitter.
    private static func simulatedRTT(
        _ path: HydrangeaDrillScenario.DirectPath, step: Int
    ) -> Double {
        path.rttMilliseconds + (step.isMultiple(of: 2) ? 1 : -1) * path.jitterMilliseconds / 2
    }

    /// One heartbeat slot per tick on each direct path: answered while the two hosts are linked,
    /// a miss otherwise. Power is each end's last published `powerSource`.
    private func heartbeats(for host: DrillFakeHost, at now: Date) -> [HydrangeaPathEvidence] {
        let step = Int((now.timeIntervalSince(Self.epoch) / options.subSecond.interval).rounded())
        return directPaths(of: host).sorted(by: { $0.key < $1.key }).compactMap { deviceID, path in
            guard isDirect(path), let peer = byDevice[deviceID] else { return nil }
            let rtt = isLinked(host, peer) ? Self.simulatedRTT(path, step: step) : nil
            return HydrangeaPathEvidence(
                peerDeviceID: deviceID,
                samples: [HydrangeaHeartbeatSample(at: now, rttMilliseconds: rtt)],
                localPower: host.presence?.powerSource, peerPower: peer.presence?.powerSource)
        }
    }

    // MARK: The network

    private func isActive(_ host: DrillFakeHost) -> Bool {
        host.state == .running && !host.drills.isBlackedOut
    }

    private func isLinked(_ a: DrillFakeHost, _ b: DrillFakeHost) -> Bool {
        a !== b && isActive(a) && isActive(b)
            && !a.partitionedFrom.contains(b.role) && !b.partitionedFrom.contains(a.role)
    }

    private func canReachRelay(_ host: DrillFakeHost) -> Bool {
        isActive(host) && !host.partitionedFrom.contains(HydrangeaDrillScenario.Roles.relay)
    }

    /// The relay keeps a silent host's socket until its ping timeout, so a host that just died
    /// still reads as present (the probe errs towards not resuscitating).
    private func relayHasHost(_ host: DrillFakeHost) -> Bool {
        canReachRelay(host)
            || clock.now().timeIntervalSince(host.lastRelayContact) < options.relayLingerSeconds
    }

    private func probe(
        from host: DrillFakeHost, about owner: DrillFakeHost
    ) async -> HydrangeaRelayPresenceProbeResult {
        let reachable = canReachRelay(host)
        let present = relayHasHost(owner)
        let clock = self.clock
        let probe = HydrangeaRelayPresenceProbe(
            sleep: { try await clock.sleep(for: $0) },
            connect: { _, _ in
                guard reachable else { throw DrillRelayUnreachable() }
                return DrillRelayRoomSocket(hostPresent: present)
            })
        return await probe.probe(
            base: URL(string: "https://relay.drill.invalid")!, membershipToken: "drill")
    }

    // MARK: One tick

    private func tick() async throws {
        let now = clock.now()
        for host in hosts where canReachRelay(host) { host.lastRelayContact = now }
        updateKnownPower(at: now)
        try await runTriggers()
        await publishPresence()

        for (index, a) in hosts.enumerated() {
            for b in hosts[(index + 1)...] {
                let linked = isLinked(a, b)
                if linked {
                    a.lastContact[b.deviceID] = now
                    b.lastContact[a.deviceID] = now
                }
                guard linked != a.linkedPeers.contains(b.deviceID) else { continue }
                if linked {
                    a.linkedPeers.insert(b.deviceID)
                    b.linkedPeers.insert(a.deviceID)
                } else {
                    a.linkedPeers.remove(b.deviceID)
                    b.linkedPeers.remove(a.deviceID)
                }
                record(
                    a.role,
                    linked ? HydrangeaDrillEventKind.peerReconnected.rawValue
                        : HydrangeaDrillEventKind.peerDisconnected.rawValue,
                    b.role)
            }
        }

        judgeDispatch()
        try await gossip(now: now)
        try await gateAndPolicy(now: now)
        await checkOwnership()
        try await checkReturns()

        for host in hosts where isActive(host) {
            guard let due = host.drills.current?.overlay.transitionDue(at: now),
                  due != host.recordedTransition
            else { continue }
            host.recordedTransition = due
            record(host.role, "transitionDue", "\(due.kind.rawValue): recorded, not performed (I2)")
        }
    }

    /// Linked hosts exchange what they own, the stamps go through each receiver's fence, and each
    /// receiver's candidate ledger folds the peer views.
    private func gossip(now: Date) async throws {
        var published: [String: [WireSessionSummary]] = [:]
        for host in hosts where isActive(host) {
            published[host.deviceID] = await summaries(ownedBy: host)
        }
        for host in hosts where isActive(host) {
            var views: [HydrangeaResuscitationPeerView] = []
            for peer in hosts where peer !== host {
                let linked = isLinked(host, peer)
                let sessions = linked ? published[peer.deviceID] ?? [] : []
                views.append(HydrangeaResuscitationPeerView(
                    deviceID: peer.deviceID, connected: linked, listed: linked,
                    sessions: sessions))
                for summary in sessions {
                    guard let stamp = summary.ownership else { continue }
                    let verdict = try await host.fence.observe(
                        sessionID: summary.sessionID, stamp)
                    if case .superseded(let after) = verdict {
                        record(
                            host.role, "steppedDown",
                            "\(name(of: summary.sessionID)) to \(role(of: after.ownerDeviceID)) "
                                + "at generation \(after.generation)")
                    }
                }
            }
            let changes = HydrangeaResuscitationLedger.reconcile(
                peers: views, known: host.candidates, now: now)
            for id in changes.removals { host.candidates[id] = nil }
            for candidate in changes.upserts { host.candidates[candidate.sessionID] = candidate }
        }
    }

    private func summaries(ownedBy host: DrillFakeHost) async -> [WireSessionSummary] {
        let stamps = await host.ownership.snapshot()
        return sessions.compactMap { session in
            guard let stamp = stamps[session.id], stamp.ownerDeviceID == host.deviceID else {
                return nil
            }
            return WireSessionSummary(
                sessionID: session.id, projectID: "drill-project", projectName: "Drill",
                backend: .claudeCode, status: .awaitingInput, title: session.name,
                branch: "nucleic/\(session.name)", lastSeq: 1, revertEpoch: nil, diffStat: nil,
                archived: false, updatedAt: Self.epoch, movedTo: nil, ownership: stamp,
                standbyDeviceID: standbyDeviceID(of: session.id, ownedBy: host))
        }
    }

    /// The standby the owner stamps on `id`'s summary: the workload's designated `standby` (B5
    /// §5.4, standing in for the "Standby Mac" pin), nil when that is the owner itself; otherwise
    /// B6's election, run from the owner's side with the real `HydrangeaStandbyElector`.
    private func standbyDeviceID(of id: SessionID, ownedBy owner: DrillFakeHost) -> String? {
        guard let name = sessions.first(where: { $0.id == id })?.name else { return nil }
        if let role = scenario.workload.first(where: { $0.name == name })?.standby {
            guard let standby = byRole[role], standby !== owner else { return nil }
            return standby.deviceID
        }
        return electedStandby(of: id, ownedBy: owner)
    }

    /// The drill project's lane namespace, whose key every refuge holds.
    static let drillProjectUUID = UUID(uuidString: "D0D0D0D0-0000-4000-8000-00000000B6B6")!

    /// B6's election as the owner runs it, over the refuges it is linked to. Observers stand for
    /// hosts that do not hold the project, so they are never peers here. A refuge's card gains the
    /// drill project's key (the runner publishes none), and a direct path its scenario round trip.
    private func electedStandby(of id: SessionID, ownedBy owner: DrillFakeHost) -> String? {
        let paths = directPaths(of: owner)
        let peers = hosts.filter { $0.isRefuge && $0 !== owner }.compactMap {
            peer -> HydrangeaStandbyElection.Peer? in
            guard let card = peer.presence else { return nil }
            let rtt = paths[peer.deviceID].flatMap { isDirect($0) ? $0.rttMilliseconds : nil }
            return HydrangeaStandbyElection.Peer(
                deviceID: peer.deviceID,
                presence: card.withDecryptableKey(Self.drillProjectUUID),
                directPath: isLinked(owner, peer), rttMilliseconds: rtt)
        }
        let session = HydrangeaStandbySession(
            sessionID: id, projectID: Self.drillProject.projectID.rawValue,
            projectUUID: Self.drillProjectUUID)
        var elector = electors[owner.deviceID] ?? HydrangeaStandbyElector()
        let elected = elector.run(
            sessions: [session],
            inputs: HydrangeaStandbyElectionInputs(
                // The runner moves no lane frames, so no refuge ever publishes coverage: the
                // grace that would set a silent standby aside never runs out here.
                policy: .init(coverageGraceSeconds: .greatestFiniteMagnitude),
                localDeviceID: owner.deviceID, ownerPresence: owner.presence,
                pin: nil, peers: peers),
            now: clock.now())
        electors[owner.deviceID] = elector
        return elected[id]
    }

    /// The manual confirmation gate (AGENT_RESUSCITATION §6.1, as `AppStore.confirmOwnerGone`
    /// applies it): the relay reports the owner absent, and this host has no live connection to
    /// it. The production monitor drives election and reconstruction unless a test overrides it.
    private func gateAndPolicy(now: Date) async throws {
        let refugeIDs = hosts.filter(\.isRefuge).map(\.deviceID).sorted()
        for host in hosts where isActive(host) {
            let stamps = await host.ownership.snapshot()
            var gone: Set<String> = []
            let owners = Set(stamps.values.map(\.ownerDeviceID)).subtracting([host.deviceID])
            for ownerID in owners.sorted() {
                guard let owner = byDevice[ownerID], !isLinked(host, owner) else { continue }
                if await probe(from: host, about: owner) == .hostAbsent { gone.insert(ownerID) }
            }
            for ownerID in gone.subtracting(host.confirmedGone).sorted() {
                record(
                    host.role, HydrangeaDrillEventKind.ownerConfirmedGone.rawValue,
                    role(of: ownerID))
            }
            host.confirmedGone = gone

            if options.policy == nil {
                let refuges = hosts.filter { $0.isRefuge && ($0 === host || isLinked(host, $0)) }
                let observations = host.candidates.values.filter {
                    stamps[$0.sessionID] == $0.ownership
                }.map { candidate in
                    // A session with a designated standby (B5 §5.3): the standby is the one peer
                    // member, holding the newest copy (its live lane); a refuge with no coverage
                    // counts only for itself, and an older snapshot than the standby's lane.
                    let standby = candidate.summary.standbyDeviceID
                    let members = refuges.filter {
                        standby == nil || $0 === host || $0.deviceID == standby
                    }.map {
                        HydrangeaResuscitationMember(deviceID: $0.deviceID, canResuscitate: true,
                            holdsProject: true, mirrorComplete: true,
                            relayReachable: canReachRelay($0),
                            newestDurableSnapshotReplica: standby == nil || $0.deviceID == standby)
                    }
                    return HydrangeaResuscitationObservation(candidate: candidate,
                        ownerConnected: host.linkedPeers.contains(candidate.ownerDeviceID),
                        standbyCovered: standby == nil
                            || members.contains { $0.deviceID == standby },
                        eligibility: host.isRefuge ? .eligible : .noCodeSource,
                        members: members)
                }
                var presence: [String: HydrangeaRelayPresenceProbeResult] = [:]
                for owner in Set(observations.map { $0.candidate.ownerDeviceID }) {
                    if let peer = byDevice[owner] { presence[owner] = await probe(from: host, about: peer) }
                }
                await host.resuscitation.update(observations, presence: presence)
                await host.resuscitation.enqueue(heartbeats(for: host, at: now))
                await host.monitor.poll()
                await host.monitor.drainReconstructions()
                let after = await host.ownership.snapshot()
                for id in after.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
                    guard let before = stamps[id], let stamp = after[id], stamp != before,
                          stamp.ownerDeviceID == host.deviceID, let previous = byDevice[before.ownerDeviceID]
                    else { continue }
                    claims.append(Claim(at: elapsed, role: host.role, session: id, stamp: stamp,
                        ownerWasRunning: isActive(previous),
                        ownerSimulating: previous.drills.current?.overlay.simulatesDeparture ?? false))
                    record(host.role, HydrangeaDrillEventKind.ownerChanged.rawValue,
                        "claimed \(name(of: id)) from \(previous.role) at generation \(stamp.generation)")
                }
                continue
            }
            guard let policy = options.policy else { continue }
            let view = DrillHostView(
                role: host.role, deviceID: host.deviceID, isRefuge: host.isRefuge, now: now,
                sessions: sessions.compactMap { session in
                    guard let stamp = stamps[session.id] else { return nil }
                    return .init(
                        id: session.id, name: session.name, storedOwner: stamp.ownerDeviceID,
                        isCandidate: host.candidates[session.id] != nil)
                },
                linkedPeers: host.linkedPeers, refugeDeviceIDs: refugeIDs, confirmedGone: gone,
                lastContact: host.lastContact, directPaths: directPaths(of: host),
                simulatedPower: knownPower)
            for id in policy.claims(view) {
                guard let before = stamps[id], let previous = byDevice[before.ownerDeviceID],
                      case .won(let stamp) = try await host.fence.claim(sessionID: id)
                else { continue }
                let ownerRunning = isActive(previous)
                let simulating = previous.drills.current?.overlay.simulatesDeparture ?? false
                claims.append(Claim(
                    at: elapsed, role: host.role, session: id, stamp: stamp,
                    ownerWasRunning: ownerRunning, ownerSimulating: simulating))
                record(
                    host.role, HydrangeaDrillEventKind.ownerChanged.rawValue,
                    "claimed \(name(of: id)) from \(previous.role) at generation "
                        + "\(stamp.generation)")
            }
        }
    }

    private func directPaths(
        of host: DrillFakeHost
    ) -> [String: HydrangeaDrillScenario.DirectPath] {
        var paths: [String: HydrangeaDrillScenario.DirectPath] = [:]
        for path in scenario.roles.directPaths ?? [] where path.between.contains(host.role) {
            guard let other = path.between.first(where: { $0 != host.role }),
                  let peer = byRole[other]
            else { continue }
            paths[peer.deviceID] = path
        }
        return paths
    }

    /// What peers last saw of each host's simulated power. A host that stops publishing keeps
    /// its last value, as its presence card would: a crash must not change what its path was.
    private func updateKnownPower(at now: Date) {
        for host in hosts where isActive(host) {
            if case .text(let value)? = host.drills.current?.overlay.value(of: .power, at: now) {
                knownPower[host.deviceID] = value
            } else {
                knownPower[host.deviceID] = nil
            }
        }
    }

    /// Each running host publishes the card its condition yields (AGENT_EVACUATION R8): the real
    /// condition through the simulated source, the bucket's hysteresis starting from its last
    /// card. A host that is down publishes nothing, so peers keep its last card.
    private func publishPresence() async {
        for host in hosts where isActive(host) {
            let condition = await host.conditions.currentCondition()
            // The departure notice of an automatic run (R8), marked as the drill's (I3).
            let departing = await evacuationNodes[host.role]?.node.evacuationDeparture
            let fields = HydrangeaPresenceConditionFields(
                condition: condition, previousBucket: host.presence?.batteryBucket,
                alwaysOn: false, failureDomain: nil,
                drill: host.conditions.drillMarker ?? (departing == nil ? nil : drillID),
                departing: departing)
            let card = RunnerPresence(
                hostName: host.role, kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
                activeSessionCount: 0, backends: [.claudeCode], projects: [Self.drillProject],
                updatedAt: Self.epoch
            ).overlaying(fields)
            guard card != host.presence else { continue }
            host.presence = card
            presenceHistory[host.role, default: []].append((elapsed, card))
            record(host.role, "presenceChanged", Self.describe(card))
        }
    }

    /// For each watched role, whether any running peer would dispatch to it or pick it as a
    /// refuge right now, judged with the real scorer from that peer's side.
    private func judgeDispatch() {
        let watched = Set((scenario.expectations.safety + scenario.expectations.liveness)
            .filter { $0.kind == .noDispatchTo }
            .map { $0.role ?? scenario.roles.subject })
        for role in watched.sorted() {
            guard let target = byRole[role] else { continue }
            var chosenBy: String?
            for observer in hosts where observer !== target && isActive(observer) {
                let candidates = hosts.compactMap { host -> MeshDispatchScorer.Candidate? in
                    guard host !== observer, let card = host.presence else { return nil }
                    return MeshDispatchScorer.Candidate(
                        hostID: host.deviceID, presence: card, live: isLinked(observer, host),
                        canAcknowledgeDispatch: true, canReceiveSessionTransfer: true)
                }
                let dispatched = MeshDispatchScorer.rank(
                    candidates: candidates, project: Self.drillProject, backend: .claudeCode)
                let refuges = MeshDispatchScorer.evacuationTargets(
                    project: Self.drillProject, backend: .claudeCode, candidates: candidates,
                    excluding: [observer.deviceID])
                if dispatched.contains(where: { $0.hostID == target.deviceID })
                    || refuges.contains(where: { $0.hostID == target.deviceID })
                {
                    chosenBy = observer.role
                    break
                }
            }
            if chosenBy != nil { dispatchableAt[role, default: []].append(elapsed) }
            let eligible = chosenBy != nil
            if lastDispatchable[role] != eligible {
                lastDispatchable[role] = eligible
                record(
                    role, "dispatchEligibility",
                    eligible ? "eligible from \(chosenBy ?? "")" : "ineligible everywhere")
            }
        }
    }

    static func describe(_ card: RunnerPresence) -> String {
        var parts = ["powerSource=\(card.powerSource?.rawValue ?? "unknown")"]
        parts.append("batteryBucket=\(card.batteryBucket?.rawValue ?? "none")")
        if card.alwaysOn { parts.append("alwaysOn") }
        if !card.hostStrain.isEmpty {
            parts.append("hostStrain=" + card.hostStrain.map(\.rawValue).joined(separator: ","))
        }
        if card.drill != nil { parts.append("drill") }
        if card.departing != nil { parts.append("departing") }
        return parts.joined(separator: " ")
    }

    /// Whether `card` shows `field` = `value`, for `presenceShows`.
    static func shows(
        _ card: RunnerPresence, _ field: String, _ value: HydrangeaDrillConditionValue
    ) -> Bool {
        switch (field, value) {
        case ("powerSource", .text(let text)): card.powerSource?.rawValue == text
        case ("batteryBucket", .text(let text)): card.batteryBucket?.rawValue == text
        case ("alwaysOn", .bool(let flag)): card.alwaysOn == flag
        case ("hostStrain", .text(let text)): card.hostStrain.contains { $0.rawValue == text }
        case ("failureDomain", .text(let text)): card.failureDomain == text
        case ("drill", .bool(let flag)): (card.drill != nil) == flag
        case ("departing", .bool(let flag)): (card.departing != nil) == flag
        default: false
        }
    }

    /// R19.6: no two running hosts hold a session at once.
    private func checkOwnership() async {
        for session in sessions {
            var holders: [String] = []
            for host in hosts where isActive(host) {
                if await host.ownership.snapshot()[session.id]?.ownerDeviceID == host.deviceID {
                    holders.append(host.role)
                }
            }
            if holders.count > 1 {
                ownershipViolations.append((
                    session.id,
                    "at \(format(elapsed))s \(session.name) is held by \(holders.joined(separator: ", "))"))
            }
        }
    }

    /// When a host comes back (running and linked to someone again), each session it started
    /// with must be intact: still its own at the baseline generation with nothing above it, or
    /// cleanly moved to a running host that holds the highest stamp.
    private func checkReturns() async throws {
        for host in hosts {
            let reachable = isActive(host) && hosts.contains { isLinked(host, $0) }
            defer { host.reachable = reachable }
            guard reachable, !host.reachable else { continue }
            var problems: [String] = []
            if host === subject {
                for session in sessions {
                    let top = await highestStamp(of: session.id)
                    let mine = try await host.ownership.sessionOwnership(id: session.id)
                    if let mine, mine == top, mine.ownerDeviceID == host.deviceID,
                       mine.generation == SessionOwnership.baselineGeneration
                    {
                        continue
                    }
                    if let mine, mine == top, let owner = byDevice[mine.ownerDeviceID],
                       owner !== host, isActive(owner)
                    {
                        continue
                    }
                    problems.append(
                        "\(session.name): stored \(describe(mine)), highest \(describe(top))")
                }
            }
            returns[host.role, default: []].append(
                problems.isEmpty ? nil : problems.joined(separator: "; "))
            record(host.role, "returned", problems.isEmpty ? "intact" : problems.joined())
        }
    }

    private func highestStamp(of id: SessionID) async -> SessionOwnership? {
        var top: SessionOwnership?
        for host in hosts {
            guard let stamp = await host.ownership.snapshot()[id] else { continue }
            if top.map({ stamp.outranks($0) }) ?? true { top = stamp }
        }
        return top
    }

    // MARK: Steps

    private func host(_ role: String?) -> DrillFakeHost { byRole[role ?? scenario.roles.subject]! }

    private func apply(_ step: HydrangeaDrillScenario.Step) async throws {
        switch step.action {
        case .set(let change):
            condition(change.role, "set", "\(change.field.rawValue)=\(change.value)") {
                try $0.set(change.field, change.value)
            }
        case .clear(let clear):
            condition(clear.role, "clear", clear.field.rawValue) { try $0.clear(clear.field) }
        case .ramp(let ramp):
            condition(
                ramp.role, "ramp",
                "\(ramp.field.rawValue) \(ramp.from)->\(ramp.to) over \(ramp.overSeconds)s"
            ) {
                try $0.ramp(ramp.field, from: ramp.from, to: ramp.to, over: ramp.overSeconds)
            }
        case .announce(let announcement):
            condition(
                announcement.role, "announce",
                "\(announcement.transition.rawValue) in \(announcement.deadlineSeconds)s"
            ) {
                try $0.announce(announcement.transition, deadlineIn: announcement.deadlineSeconds)
            }
        case .evacuate(let evacuation):
            try await evacuate(host(evacuation.role))
        case .wait(let wait):
            if let seconds = wait.seconds {
                try await advance(to: elapsed + seconds)
            } else if let event = wait.event, let timeout = wait.timeoutSeconds {
                let start = elapsed
                let seen = events.count
                while elapsed < start + timeout - 1e-9,
                      !events[seen...].contains(where: { $0.kind == event.rawValue })
                {
                    try await advance(to: elapsed + tickSeconds)
                }
                if !events[seen...].contains(where: { $0.kind == event.rawValue }) {
                    record(nil, "waitTimedOut", event.rawValue)
                }
            }
        case .fault(let fault):
            try await apply(fault)
        }
    }

    private func condition(
        _ role: String?, _ kind: String, _ detail: String,
        _ change: (HydrangeaDrillController) throws -> Void
    ) {
        let target = host(role)
        do {
            try change(target.drills)
            if firstConditionAt[target.role] == nil { firstConditionAt[target.role] = elapsed }
            record(target.role, kind, detail)
        } catch {
            record(target.role, kind, "ignored: \(target.role) runs no drill (\(error))")
        }
    }

    private func apply(_ fault: HydrangeaDrillScenario.Fault) async throws {
        let target = host(fault.role)
        let now = clock.now()
        switch fault.kind {
        case .crash:
            crashHost(target, detail: "no goodbye")
        case .processCrash:
            // The machine stays up and its kernel closes the dead process's sockets, so the relay
            // drops the host from its room at once instead of keeping it until its ping timeout.
            crashHost(target, detail: "process gone, sockets closed")
            target.lastRelayContact = .distantPast
        case .relaunch:
            guard target.state == .crashed else { break }
            target.state = .running
            target.confirmedGone = []
            // A relaunch drops every override and fault (I4); the harness keeps the host in the
            // drill with what is left of the expiry.
            let remaining = expiryScenarioSeconds - elapsed
            if remaining > 0 {
                try target.drills.start(
                    id: drillID, scenarioName: scenario.name, expirySeconds: remaining)
            }
            record(target.role, "relaunch", "overrides and faults dropped")
        case .freeze:
            target.state = .frozen
            faultTimes.append((elapsed, target.role))
            record(target.role, "freeze", "connections stall, the clock stops for it")
        case .thaw:
            if target.state == .frozen { target.state = .running }
            record(target.role, "thaw", "")
        case .partition:
            let relay = HydrangeaDrillScenario.Roles.relay
            let targets = fault.from ?? (scenario.roles.hosts.filter { $0 != target.role } + [relay])
            for other in targets {
                target.partitionedFrom.insert(other)
                byRole[other]?.partitionedFrom.insert(target.role)
            }
            record(target.role, "partition", targets.joined(separator: ","))
        case .heal:
            heal(target)
            record(target.role, "heal", "")
        case .blackout, .cutAt, .refugeRefuses, .refugeDeparts, .windDownHangs:
            guard let point = HydrangeaDrillFaultPoint(fault, drill: drillID, now: now) else {
                break
            }
            do {
                try target.drills.arm(point)
                if fault.kind == .blackout { faultTimes.append((elapsed, target.role)) }
                record(target.role, fault.kind.rawValue, "node fault point armed")
            } catch {
                record(target.role, fault.kind.rawValue, "ignored: \(error)")
            }
        case .sigterm:
            let grace = fault.seconds ?? 0
            scheduledCrashes.append((elapsed + grace, target.role))
            if automaticEvacuation {
                // The runner's SIGTERM path (R4, R18): the node announces `terminate` with the
                // grace period as its deadline and evacuates within it.
                record(target.role, "sigterm", "evacuates within \(grace)s, then exits")
                try await feedTriggers(target) { node in
                    await node.announceTermination(graceSeconds: grace)
                }
            } else {
                record(target.role, "sigterm", "exits after \(grace)s; no evacuation runs")
            }
        case .degrade:
            record(target.role, "degrade", "no effect: the fake mesh has no link budget")
        }
    }

    private func crashHost(_ host: DrillFakeHost, detail: String) {
        guard host.state != .crashed else { return }
        host.state = .crashed
        // The process is gone, and its in-memory drill state with it, including the node that
        // ran its evacuations and the trigger table's history.
        host.drills.stop()
        evacuationNodes[host.role] = nil
        lastTriggerCondition[host.role] = nil
        lastTriggerLevel[host.role] = nil
        faultTimes.append((elapsed, host.role))
        record(host.role, "crash", detail)
    }

    private func heal(_ host: DrillFakeHost) {
        host.partitionedFrom.removeAll()
        for other in hosts { other.partitionedFrom.remove(host.role) }
    }

    /// I4: the end of a drill drops every override and fault. A crashed host stays down; only a
    /// relaunch brings it back.
    private func endDrill(_ endedBy: HydrangeaDrillReport.EndedBy) {
        for host in hosts {
            host.drills.stop()
            if host.state == .frozen { host.state = .running }
            heal(host)
        }
        drillEndedAt = elapsed
        record(nil, "drillEnded", endedBy.rawValue)
    }

    // MARK: Judging

    private func ids(_ expectation: HydrangeaDrillScenario.Expectation) -> Set<SessionID> {
        Set(sessions.filter { expectation.session == nil || $0.name == expectation.session }
            .map(\.id))
    }

    private func evaluate(
        _ expectation: HydrangeaDrillScenario.Expectation,
        set: HydrangeaDrillReport.ExpectationSet
    ) async -> HydrangeaDrillReport.Outcome {
        let missing = (expectation.requires ?? []).filter { !capabilities.contains($0) }
        if !missing.isEmpty { return .pending(missing: missing.sorted()) }
        let scope = ids(expectation)
        let scopedClaims = claims.filter { scope.contains($0.session) }
        let role = expectation.role ?? scenario.roles.subject
        switch expectation.kind {
        case .exactlyOneOwner:
            let violations = ownershipViolations.filter { scope.contains($0.session) }
            return violations.first.map { .fail($0.detail) } ?? .pass
        case .nothingSeizedBy:
            let seized = scopedClaims.filter { $0.role == role }
            return seized.first.map {
                .fail("\(role) claimed \(name(of: $0.session)) at \(format($0.at))s")
            } ?? .pass
        case .neverConfirmsGone:
            let confirmed = events.first {
                $0.role == role && $0.kind == HydrangeaDrillEventKind.ownerConfirmedGone.rawValue
            }
            return confirmed.map {
                .fail("\(role) confirmed \($0.detail) gone at \(format($0.at))s")
            } ?? .pass
        case .intactOnReturn:
            guard let checks = returns[role], !checks.isEmpty else {
                return .fail("\(role) never left and came back")
            }
            return checks.compactMap { $0 }.first.map { .fail($0) } ?? .pass
        case .noResuscitationFromSimulatedDeparture:
            let bad = scopedClaims.first { $0.ownerWasRunning && $0.ownerSimulating }
            return bad.map {
                .fail("\($0.role) took \(name(of: $0.session)) from a running host whose "
                    + "departure was simulated")
            } ?? .pass
        case .noTakeover:
            return scopedClaims.first.map {
                .fail("\($0.role) took \(name(of: $0.session)) at \(format($0.at))s")
            } ?? .pass
        case .promoted:
            guard let lost = faultTimes.first(where: { $0.role == scenario.roles.subject }) else {
                return .fail("no fault took \(scenario.roles.subject) away")
            }
            let within = expectation.withinSeconds ?? 0
            for id in scope.sorted(by: { $0.rawValue < $1.rawValue }) {
                // A session the subject's own evacuation had already moved needs no promotion:
                // "whatever the evacuation did not move" (battery-lies).
                if let ended = evacuationOutcomes[id], ended.role == scenario.roles.subject,
                   ended.outcome.countsAsMoved {
                    continue
                }
                let promoted = claims.contains {
                    $0.session == id && $0.role == role && $0.at >= lost.at - 1e-9
                        && $0.at <= lost.at + within + 1e-9
                }
                if !promoted {
                    return .fail("\(name(of: id)) was not promoted to \(role) within \(within)s")
                }
            }
            return .pass
        case .stepsDown:
            for id in scope {
                let stepped = events.contains {
                    $0.role == role && $0.kind == "steppedDown"
                        && $0.detail.hasPrefix("\(name(of: id)) ")
                }
                if !stepped { return .fail("\(role) did not step down from \(name(of: id))") }
            }
            return .pass
        case .evacuationStarted:
            let started = events.contains { $0.role == role && $0.kind == "evacuationStarted" }
            return started ? .pass : .fail("\(role) never started an evacuation")
        case .evacuationOutcome:
            return judgeEvacuationOutcome(expectation, role: role, scope: scope)
        case .standbyLive, .standbyCoverage, .promotedFromLane:
            // Judged by the lane runners (HydrangeaDrillStandbyLaneTests,
            // HydrangeaDrillPromotionFromLaneTests): this runner moves no lane frames, so it
            // reports them pending even if a scenario forgot `requires`.
            return .pending(missing: [.liveLanes])
        case .presenceShows:
            guard let field = expectation.field, let value = expectation.value else {
                return .fail("presenceShows needs a field and a value")
            }
            let deadline = expectation.withinSeconds ?? .infinity
            let shown = (presenceHistory[role] ?? []).first {
                $0.at <= deadline + 1e-9 && Self.shows($0.card, field, value)
            }
            return shown == nil
                ? .fail("\(role)'s presence never showed \(field)=\(value)")
                : .pass
        case .noDispatchTo:
            guard let start = firstConditionAt[role] else {
                return .fail("no condition step was aimed at \(role)")
            }
            let end = min(
                start + (expectation.withinSeconds ?? .infinity), drillEndedAt ?? elapsed)
            let chosen = (dispatchableAt[role] ?? []).first {
                $0 > start + 1e-9 && $0 <= end + 1e-9
            }
            return chosen.map {
                .fail("a peer would have dispatched to \(role) at \(format($0))s")
            } ?? .pass
        }
    }

    // MARK: Records

    private func record(_ role: String?, _ kind: String, _ detail: String) {
        events.append(HydrangeaDrillReport.Event(
            drillID: drillID, at: (elapsed * 1000).rounded() / 1000, role: role, kind: kind,
            detail: detail))
    }

    private func name(of id: SessionID) -> String {
        sessions.first { $0.id == id }?.name ?? id.rawValue
    }

    private func role(of deviceID: String) -> String { byDevice[deviceID]?.role ?? deviceID }

    private func describe(_ stamp: SessionOwnership?) -> String {
        stamp.map { "\(role(of: $0.ownerDeviceID))@\($0.generation)" } ?? "none"
    }

    private func format(_ seconds: Double) -> String { String(format: "%.1f", seconds) }
}

// MARK: Explicit evacuation (B1 D1, `manualEvacuation`)

extension HydrangeaDrillNodeRunner {
    /// How long a `pipelineBusy` session's pipeline keeps running once an evacuation starts,
    /// inside the sweep's 60 s wait, so it moves after the wait.
    static let drillPipelineSeconds: TimeInterval = 10

    /// The `.evacuate` step: `source`'s real node plans over the fake mesh's presence and runs
    /// its sweep through the fake 2PC. It takes no drill time unless a hold makes it wait.
    private func evacuate(_ source: DrillFakeHost) async throws {
        guard isActive(source) else {
            record(source.role, "evacuateRequested", "ignored: \(source.role) is not running")
            return
        }
        let (node, delegate) = evacuationNode(for: source)
        let owned = await source.ownership.snapshot()
        let kinds = Dictionary(
            scenario.workload.map { ($0.name, $0.kind) }, uniquingKeysWith: { first, _ in first })
        delegate.prepare(
            sessions.compactMap { session in
                guard owned[session.id]?.ownerDeviceID == source.deviceID,
                      let kind = kinds[session.name]
                else { return nil }
                return .workload(session.id, kind: kind, project: Self.drillProject)
            },
            pipelineFreeAt: clock.now() + Self.drillPipelineSeconds)
        let refuges = hosts.compactMap { peer -> MeshDispatchScorer.Candidate? in
            guard peer !== source, let card = peer.presence else { return nil }
            return MeshDispatchScorer.Candidate(
                hostID: peer.deviceID, presence: card, live: isLinked(source, peer),
                canAcknowledgeDispatch: true, canReceiveSessionTransfer: true)
        }
        let side = { (host: DrillFakeHost) in
            DrillEvacuation2PC.Side(
                deviceID: host.deviceID, ownership: host.ownership, drills: host.drills)
        }
        let clock = self.clock
        let moves = DrillEvacuation2PC(
            source: side(source), peers: hosts.filter { $0 !== source }.map(side),
            refuges: refuges, now: { clock.now() })

        let progress = node.evacuationEvents
        let completion = EvacuationCompletion()
        let task = Task { () -> HydrangeaEvacuationRun? in
            let run = await HydrangeaNode.$evacuationTransferOperation.withValue({ _, request in
                try await moves.transfer(request)
            }) {
                await HydrangeaNode.$evacuationRefugeSource.withValue({ _ in moves.refuges() }) {
                    try? await node.evacuate(HydrangeaEvacuationRequest())
                }
            }
            await completion.finish()
            return run
        }
        // The mesh holds still while the sweep runs, so no tick reads a move half-applied (the
        // claim detector would take it for a takeover). Drill time moves only while the sweep
        // itself waits on it, for a hold; the ticks it skips are not replayed.
        let baseline = clock.pendingSleepers
        while !(await completion.isFinished) {
            if clock.pendingSleepers > baseline {
                clock.advance(by: .milliseconds(Int64((tickSeconds * 1000).rounded())))
            } else {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        guard let run = await task.value else {
            record(source.role, "evacuateRequested", "refused by the node")
            return
        }
        var iterator = progress.makeAsyncIterator()
        while let event = await iterator.next() {
            recordEvacuation(event, by: source)
            if case .finished = event { break }
        }
        for (id, outcome) in run.outcomes { evacuationOutcomes[id] = (source.role, outcome) }
        for deviceID in moves.departures.sorted() {
            if let refuge = byDevice[deviceID] {
                crashHost(refuge, detail: "departed mid-move (refugeDeparts)")
            }
        }
        for (id, deviceID) in moves.awaitingActivation {
            record(
                role(of: deviceID), "flaggedForActivation",
                "\(name(of: id)): tombstoned at \(source.role), staged here, not activated (R14)")
        }
    }

    private func evacuationNode(
        for host: DrillFakeHost
    ) -> (node: HydrangeaNode, delegate: ScriptedEvacuationDelegate) {
        if let built = evacuationNodes[host.role] { return built }
        let clock = self.clock
        let delegate = ScriptedEvacuationDelegate(now: { clock.now() })
        let node = makeEvacuationTestNode(
            hostID: host.deviceID, hostName: host.role, delegate: delegate,
            clock: clock.nodeClock,
            root: host.resuscitationRoot.appendingPathComponent("evacuation", isDirectory: true))
        evacuationNodes[host.role] = (node, delegate)
        return (node, delegate)
    }

    private func recordEvacuation(_ event: HydrangeaEvacuationEvent, by source: DrillFakeHost) {
        switch event {
        case .started(let plan):
            record(
                source.role, "evacuationStarted",
                "\(plan.movable.count) to move, \(plan.stranded.count) stranded")
        case .moving(let id, let refuge):
            record(source.role, "evacuationMoving", "\(name(of: id)) -> \(role(of: refuge))")
        case .moved(let id, let outcome):
            switch outcome {
            case .moved(let refuge):
                record(source.role, "evacuationMoved", "\(name(of: id)) -> \(role(of: refuge))")
            case .movedAckPending(let refuge):
                record(
                    source.role, "evacuationMoved",
                    "\(name(of: id)) -> \(role(of: refuge)), acknowledgement pending")
            case .refused, .stranded, .cancelled:
                break
            }
        case .stranded(let id, let reason):
            record(source.role, "evacuationStranded", "\(name(of: id)): \(reason.rawValue)")
        case .cancelled:
            record(source.role, "evacuationCancelled", "")
        case .finished(let run):
            record(
                source.role, "evacuationFinished",
                "\(run.movedCount) moved, \(run.strandedCount) stranded")
        }
    }

    /// `evacuationOutcome`: every session in scope was covered by `role`'s evacuation and ended
    /// with the wanted outcome, reason and refuge.
    private func judgeEvacuationOutcome(
        _ expectation: HydrangeaDrillScenario.Expectation, role: String, scope: Set<SessionID>
    ) -> HydrangeaDrillReport.Outcome {
        guard let wanted = expectation.outcome else {
            return .fail("evacuationOutcome needs an outcome")
        }
        for id in scope.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let ended = evacuationOutcomes[id], ended.role == role else {
                return .fail("\(name(of: id)) was not evacuated by \(role)")
            }
            let (kind, reason, refuge): (String, String?, String?) = switch ended.outcome {
            case .moved(let refuge): ("moved", nil, refuge)
            case .movedAckPending(let refuge): ("movedAckPending", nil, refuge)
            case .refused(let reason): ("refused", reason.rawValue, nil)
            case .stranded(let reason): ("stranded", reason.rawValue, nil)
            case .cancelled: ("cancelled", nil, nil)
            }
            let landed = refuge.map { self.role(of: $0) }
            if kind != wanted || (expectation.reason.map { $0 != reason } ?? false)
                || (expectation.refuge.map { $0 != landed } ?? false)
            {
                let detail = [kind, reason, landed.map { "on \($0)" }].compactMap { $0 }
                    .joined(separator: " ")
                return .fail("\(name(of: id)) ended \(detail)")
            }
        }
        return .pass
    }
}

// MARK: Automatic triggers (B3 `evacuation`)

extension HydrangeaDrillNodeRunner {
    /// A scenario that needs `evacuation` (an expectation names it) turns the nodes' automatic
    /// evacuation on. A scenario that does not leaves every node's policy at its default (`auto`
    /// off), so the B1 scenarios behave exactly as before.
    var automaticEvacuation: Bool {
        (scenario.expectations.safety + scenario.expectations.liveness).contains {
            $0.requires?.contains(.evacuation) == true
        }
    }

    /// R4 on the node runner: every running host's new condition (the real one through the
    /// simulated source, so `set`, `ramp` and `announce` steps arrive as the OS would deliver
    /// them) goes through a real node's trigger table. A row that fires at Soon or Imminent
    /// starts a real run over the fake mesh. A host whose condition shows nothing the table
    /// reads never gets a node.
    func runTriggers() async throws {
        guard automaticEvacuation else { return }
        for host in hosts where isActive(host) {
            let condition = await host.conditions.currentCondition()
            guard lastTriggerCondition[host.role] != condition else { continue }
            lastTriggerCondition[host.role] = condition
            if evacuationNodes[host.role] == nil {
                let probe = HydrangeaEvacuationTriggers.evaluate(
                    condition, state: .init(), policy: HydrangeaEvacuationPolicy(auto: true),
                    ownedSessions: 1, now: clock.now())
                if probe.decision.entries.isEmpty { continue }
            }
            try await feedTriggers(host) { node in await node.hostConditionDidChange(condition) }
        }
    }

    /// Runs `feed` against `source`'s node with the fake 2PC and the fake mesh's refuges bound,
    /// then drives any automatic run it started to its end (the mesh holds still meanwhile, as
    /// for `.evacuate`) and records what happened.
    func feedTriggers(
        _ source: DrillFakeHost, _ feed: (HydrangeaNode) async -> Void
    ) async throws {
        let fresh = evacuationNodes[source.role] == nil
        let (node, delegate) = evacuationNode(for: source)
        if fresh {
            // A drill takes a simulated lease for the R10 bridge (R19.2), and the scenario's
            // `evacuation` expectations turn the node's automatic evacuation on.
            delegate.sleepAssertionPort = HydrangeaSimulatedPowerAssertion()
            await node.setEvacuationPolicy(HydrangeaEvacuationPolicy(auto: true))
            await node.startEvacuationTriggers(watchLockHandover: false)
        }
        let owned = await source.ownership.snapshot()
        let kinds = Dictionary(
            scenario.workload.map { ($0.name, $0.kind) }, uniquingKeysWith: { first, _ in first })
        delegate.prepare(
            sessions.compactMap { session in
                guard owned[session.id]?.ownerDeviceID == source.deviceID,
                      let kind = kinds[session.name]
                else { return nil }
                return .workload(session.id, kind: kind, project: Self.drillProject)
            },
            pipelineFreeAt: clock.now() + Self.drillPipelineSeconds)
        let refuges = hosts.compactMap { peer -> MeshDispatchScorer.Candidate? in
            guard peer !== source, let card = peer.presence else { return nil }
            return MeshDispatchScorer.Candidate(
                hostID: peer.deviceID, presence: card, live: isLinked(source, peer),
                canAcknowledgeDispatch: true, canReceiveSessionTransfer: true)
        }
        let side = { (host: DrillFakeHost) in
            DrillEvacuation2PC.Side(
                deviceID: host.deviceID, ownership: host.ownership, drills: host.drills)
        }
        let clock = self.clock
        let moves = DrillEvacuation2PC(
            source: side(source), peers: hosts.filter { $0 !== source }.map(side),
            refuges: refuges, now: { clock.now() })

        let progress = node.evacuationEvents
        let before = await node.completedAutomaticRunCount
        await HydrangeaNode.$evacuationTransferOperation.withValue({ _, request in
            try await moves.transfer(request)
        }) {
            await HydrangeaNode.$evacuationRefugeSource.withValue({ _ in moves.refuges() }) {
                await feed(node)
            }
        }

        // The mesh holds still while the sweep runs, so no tick reads a move half-applied. Drill
        // time moves only while the sweep itself waits on it, for a hold; the node's own timers
        // (the OS-deadline cutoff, the bridge budget) are not the sweep's waits.
        let baseline = clock.pendingSleepers
        var spins = 0
        while await node.automaticRunInFlight {
            let timers = await node.automaticRunTimerCount
            if clock.pendingSleepers > baseline + timers {
                clock.advance(by: .milliseconds(Int64((tickSeconds * 1000).rounded())))
            } else {
                try await Task.sleep(for: .milliseconds(1))
            }
            spins += 1
            if spins > 30_000 {
                record(source.role, "evacuationTimedOut", "an automatic run did not end")
                break
            }
        }

        if let decision = await node.evacuationTriggerDecision {
            if !decision.fired.isEmpty || lastTriggerLevel[source.role] != decision.level {
                record(
                    source.role, "trigger",
                    "\(decision.level) \(decision.fired.map(\.rawValue).joined(separator: ","))")
                lastTriggerLevel[source.role] = decision.level
            }
        }
        let completed = await node.completedAutomaticRunCount - before
        guard completed > 0 else { return }
        var open = 0
        var finished = 0
        var iterator = progress.makeAsyncIterator()
        while finished < completed, let event = await iterator.next() {
            recordEvacuation(event, by: source)
            switch event {
            case .started: open += 1
            case .finished(let run):
                finished += 1
                open -= 1
                for (id, outcome) in run.outcomes { evacuationOutcomes[id] = (source.role, outcome) }
            default: break
            }
        }
        if let report = await node.lastSleepBridgeReport, recordedBridges.insert(report.evacuationID).inserted {
            record(
                source.role, "bridge",
                "\(report.outcome.rawValue)"
                    + (report.simulated ? " (simulated lease, pmset never called)" : "")
                    + " after \(format(report.releasedAt.timeIntervalSince(report.takenAt)))s "
                    + "of \(format(report.budgetSeconds))s")
        }
        for deviceID in moves.departures.sorted() {
            if let refuge = byDevice[deviceID] {
                crashHost(refuge, detail: "departed mid-move (refugeDeparts)")
            }
        }
        for (id, deviceID) in moves.awaitingActivation {
            record(
                role(of: deviceID), "flaggedForActivation",
                "\(name(of: id)): tombstoned at \(source.role), staged here, not activated (R14)")
        }
    }
}

extension RunnerPresence {
    /// The card with one more decryptable project key (generation 1): the drill runner's refuges
    /// hold the drill project's key without publishing it.
    func withDecryptableKey(_ projectUUID: UUID) -> RunnerPresence {
        RunnerPresence(
            hostName: hostName, kind: kind, canRunAgents: canRunAgents,
            acceptsMeshDispatch: acceptsMeshDispatch, activeSessionCount: activeSessionCount,
            maxConcurrent: maxConcurrent, backends: backends, projects: projects,
            canCreateProjects: canCreateProjects, updatedAt: updatedAt,
            canMaterializeProjects: canMaterializeProjects,
            decryptableProjectKeyGenerations: decryptableProjectKeyGenerations
                + [HydrangeaDecryptableProjectKey(projectUUID: projectUUID, generation: 1)],
            environmentProfile: environmentProfile, powerSource: powerSource,
            batteryBucket: batteryBucket, alwaysOn: alwaysOn, hostStrain: hostStrain,
            failureDomain: failureDomain, drill: drill, departing: departing,
            standbyCoverage: standbyCoverage)
    }
}
