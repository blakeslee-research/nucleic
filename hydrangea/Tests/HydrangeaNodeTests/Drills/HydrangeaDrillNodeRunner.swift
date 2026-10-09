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
// The node has no detection, election or automatic failover yet (platform plan B4), so nothing
// here claims a session unless a test injects a `DrillFailoverPolicy`. Without one the runner has
// no capabilities, and every liveness expectation reports pending.

/// One host's session rows, reduced to their stamps, with the compare-and-set a real store must
/// provide (the contract `HydrangeaSessionOwnershipPersistence` documents).
actor DrillOwnershipStore: HydrangeaSessionOwnershipPersistence {
    private var stamps: [SessionID: SessionOwnership] = [:]

    func seed(_ id: SessionID, _ stamp: SessionOwnership) { stamps[id] = stamp }

    func sessionOwnership(id: SessionID) async throws -> SessionOwnership? { stamps[id] }

    func claimSession(
        id: SessionID, _ claim: SessionOwnership, at: Date
    ) async throws -> SessionOwnership? {
        guard let current = stamps[id] else { return nil }
        if claim.outranks(current) { stamps[id] = claim }
        return stamps[id]
    }

    func snapshot() -> [SessionID: SessionOwnership] { stamps }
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

    init(role: String, isRefuge: Bool, clock: HydrangeaDrillVirtualClock) {
        self.role = role
        self.deviceID = "drill-host-\(role)"
        self.isRefuge = isRefuge
        self.fence = HydrangeaSessionFence(
            localDeviceID: deviceID, persistence: ownership, now: { clock.now() })
        self.drills = HydrangeaDrillController(
            options: HydrangeaNode.DrillOptions(), clock: clock.nodeClock)
        self.lastRelayContact = clock.now()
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

/// Detection and election, injected. The node has none yet (B4); tests inject reference policies
/// to prove the harness can see both a correct takeover and an unsafe one.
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
            let host = DrillFakeHost(role: role, isRefuge: refuges.contains(role), clock: clock)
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

    var capabilities: Set<HydrangeaDrillCapability> { options.policy?.capabilities ?? [] }

    private var elapsed: Double { clock.now().timeIntervalSince(Self.epoch) }

    private var subject: DrillFakeHost { byRole[scenario.roles.subject]! }

    func run() async throws -> HydrangeaDrillReport {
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
                    deviceID: peer.deviceID, connected: linked, sessions: sessions))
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
                archived: false, updatedAt: Self.epoch, movedTo: nil, ownership: stamp)
        }
    }

    /// The manual confirmation gate (AGENT_RESUSCITATION §6.1, as `AppStore.confirmOwnerGone`
    /// applies it): the relay reports the owner absent, and this host has no live connection to
    /// it. Then the injected policy, if any, decides what to claim.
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
            record(
                host(evacuation.role).role, "evacuateRequested",
                "not run: the node has no evacuation yet (capability evacuation)")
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
            record(target.role, "sigterm", "exits after \(grace)s; no evacuation runs")
        case .degrade:
            record(target.role, "degrade", "no effect: the fake mesh has no link budget")
        }
    }

    private func crashHost(_ host: DrillFakeHost, detail: String) {
        guard host.state != .crashed else { return }
        host.state = .crashed
        // The process is gone, and its in-memory drill state with it.
        host.drills.stop()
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
            return .fail("the node runner cannot observe an evacuation")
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
