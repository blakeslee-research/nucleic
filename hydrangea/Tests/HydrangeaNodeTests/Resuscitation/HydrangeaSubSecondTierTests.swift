import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity
@testable import HydrangeaMesh
@testable import HydrangeaNode

private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

/// Heartbeats at the default 100 ms, `seconds` of them, starting `start` seconds after the epoch.
/// Every `step`th beat (when set) takes `slow` ms instead of the usual ~0.4.
private func beats(
    from start: Double = 0, seconds: Double, rtt: Double = 0.4, every step: Int = 0, slow: Double = 8,
    miss: (Int) -> Bool = { _ in false }
) -> [HydrangeaHeartbeatSample] {
    let count = Int((seconds * 10).rounded())
    return (0..<count).map { index in
        let at = epoch.addingTimeInterval(start + Double(index) * 0.1)
        if miss(index) { return HydrangeaHeartbeatSample(at: at, rttMilliseconds: nil) }
        let slowBeat = step > 0 && index % step == 0
        // Alternate around the mean so jitter is non-zero but small.
        let value = slowBeat ? slow : rtt + (index.isMultiple(of: 2) ? 0.05 : -0.05)
        return HydrangeaHeartbeatSample(at: at, rttMilliseconds: value)
    }
}

private func evidence(
    _ samples: [HydrangeaHeartbeatSample], local: HydrangeaPowerSource? = .ac,
    peer: HydrangeaPowerSource? = .ac, direct: Bool = true
) -> HydrangeaPathEvidence {
    HydrangeaPathEvidence(
        peerDeviceID: "owner", samples: samples, direct: direct, localPower: local, peerPower: peer)
}

@Suite struct HydrangeaPathQualifierTests {
    private func qualifier() -> HydrangeaPathQualifier { .init(parameters: .init()) }

    @Test func aPathQualifiesOnlyAfterTheFullCleanWindow() {
        var q = qualifier()
        q.ingest(evidence(beats(seconds: 59.9)))
        #expect(!q.isQualified)
        q.ingest(evidence(beats(from: 59.9, seconds: 0.2)))
        #expect(q.isQualified)
        #expect(q.qualifiedAtLastReply)
    }

    @Test func powerThatIsNotKnownToBeACOnBothEndsNeverQualifies() {
        let cases: [(HydrangeaPowerSource?, HydrangeaPowerSource?)] = [
            (nil, .ac), (.ac, nil), (.battery, .ac), (.ac, .battery)]
        for (local, peer) in cases {
            var q = qualifier()
            q.ingest(evidence(beats(seconds: 70), local: local, peer: peer))
            #expect(!q.isQualified)
            #expect(!q.isSuspect(at: epoch.addingTimeInterval(200)))
        }
    }

    @Test func aPathThatIsNotDirectNeverQualifies() {
        var q = qualifier()
        q.ingest(evidence(beats(seconds: 70), direct: false))
        #expect(!q.isQualified)
    }

    @Test func eitherEndLeavingACDisqualifiesAtOnceAndTheWindowStartsOver() {
        var q = qualifier()
        q.ingest(evidence(beats(seconds: 61)))
        #expect(q.isQualified)
        q.ingest(evidence([], peer: .battery))
        #expect(!q.isQualified)
        #expect(!q.qualifiedAtLastReply)
        // Back on AC: a fresh 60 s, not the old window.
        q.ingest(evidence(beats(from: 61, seconds: 59)))
        #expect(!q.isQualified)
        q.ingest(evidence(beats(from: 120, seconds: 2)))
        #expect(q.isQualified)
    }

    @Test func aSlowTailKeepsAPathFromQualifying() {
        var q = qualifier()
        // 2% of heartbeats at 8 ms: p99 is 8 ms.
        q.ingest(evidence(beats(seconds: 61, every: 50)))
        #expect(!q.isQualified)
    }

    @Test func jitterOverTheThresholdKeepsAPathFromQualifying() {
        var q = qualifier()
        let samples = (0..<620).map { index in
            HydrangeaHeartbeatSample(
                at: epoch.addingTimeInterval(Double(index) * 0.1),
                rttMilliseconds: index.isMultiple(of: 2) ? 0.5 : 3)
        }
        q.ingest(evidence(samples))
        #expect(!q.isQualified)
    }

    @Test func aQualifiedPathRidesOutNoiseBetweenOneAndTwoTimesTheThreshold() {
        var q = qualifier()
        q.ingest(evidence(beats(seconds: 61)))
        #expect(q.isQualified)
        // 2% of heartbeats at 8 ms for a while: over the qualify bar, under twice it.
        q.ingest(evidence(beats(from: 61, seconds: 60, every: 50, slow: 8)))
        #expect(q.isQualified)
    }

    @Test func anExcursionOverTwiceTheThresholdDisqualifiesAndRequalifyingNeedsACleanWindow() {
        var q = qualifier()
        q.ingest(evidence(beats(seconds: 61)))
        q.ingest(evidence(beats(from: 61, seconds: 10, every: 10, slow: 20)))
        #expect(!q.isQualified)
        // The ten slow beats stay in the window until 60 s after them, over 1% of it.
        q.ingest(evidence(beats(from: 71, seconds: 49)))
        #expect(!q.isQualified)
        q.ingest(evidence(beats(from: 120, seconds: 12)))
        #expect(q.isQualified)
    }

    @Test func lossOverOnePercentDisqualifiesButTwoLostHeartbeatsDoNot() {
        var q = qualifier()
        q.ingest(evidence(beats(seconds: 61)))
        q.ingest(evidence(beats(from: 61, seconds: 0.2, miss: { _ in true })))
        #expect(q.isQualified)
        #expect(q.consecutiveMisses == 2)
        q.ingest(evidence(beats(from: 61.2, seconds: 0.1)))
        #expect(q.consecutiveMisses == 0)
        // Ten lost in a row is well over 1% of the window.
        q.ingest(evidence(beats(from: 61.3, seconds: 1, miss: { _ in true })))
        #expect(!q.isQualified)
    }

    @Test func theOwnerIsSuspectAfterThreeSilentSlotsOnAQualifiedPathNotBefore() {
        var q = qualifier()
        q.ingest(evidence(beats(seconds: 61)))
        let last = q.lastReplyAt ?? epoch
        #expect(abs(last.timeIntervalSince(epoch) - 60.9) < 1e-3)
        #expect(!q.isSuspect(at: last.addingTimeInterval(0.2)))
        #expect(q.isSuspect(at: last.addingTimeInterval(0.3)))
        // Misses reported by the sampler change nothing about the arithmetic.
        q.ingest(evidence(beats(from: 61, seconds: 0.2, miss: { _ in true })))
        #expect(q.isSuspect(at: last.addingTimeInterval(0.3)))
    }

    @Test func anUnqualifiedPathNeverRaisesSuspicion() {
        var q = qualifier()
        q.ingest(evidence(beats(seconds: 30)))
        #expect(!q.isSuspect(at: epoch.addingTimeInterval(500)))
    }

    @Test func aGapInTheStreamBreaksContinuity() {
        var q = qualifier()
        q.ingest(evidence(beats(seconds: 61)))
        q.ingest(evidence(beats(from: 90, seconds: 1)))
        #expect(!q.isQualified)
        #expect(!q.qualifiedAtLastReply)
    }

    @Test func customParametersMoveTheBars() {
        var q = HydrangeaPathQualifier(parameters: .init(
            heartbeatMilliseconds: 100, missTolerance: 1, maxP99RTTMilliseconds: 0.1,
            maxJitterMilliseconds: 1, qualificationWindowSeconds: 5))
        q.ingest(evidence(beats(seconds: 6)))
        #expect(!q.isQualified, "0.4 ms is over a 0.1 ms bar")
        var easy = HydrangeaPathQualifier(parameters: .init(qualificationWindowSeconds: 5))
        easy.ingest(evidence(beats(seconds: 6)))
        #expect(easy.isQualified)
    }
}

@Suite struct HydrangeaSubSecondParameterCodingTests {
    @Test func defaultsEncodeToNothingAndAreOmittedFromTheConfiguration() throws {
        #expect(String(decoding: try JSONEncoder().encode(HydrangeaSubSecondParameters()), as: UTF8.self) == "{}")
        let configuration = HydrangeaNode.Configuration(
            hostName: "Studio", selfKind: .mac,
            transports: TransportSelection(enabled: [.lan], directPathEnabled: true),
            inboundPairingPolicy: .requireApproval,
            durabilityStoreRoot: URL(fileURLWithPath: "/tmp/carbon", isDirectory: true))
        let encoded = String(decoding: try JSONEncoder().encode(configuration), as: UTF8.self)
        #expect(!encoded.contains("subSecondDetection"))
        var tuned = configuration
        tuned.subSecondDetection.missTolerance = 5
        let data = try JSONEncoder().encode(tuned)
        #expect(String(decoding: data, as: UTF8.self).contains(#""subSecondDetection":{"missTolerance":5}"#))
        #expect(try JSONDecoder().decode(HydrangeaNode.Configuration.self, from: data) == tuned)
    }

    @Test func nonDefaultsRoundTripAndPartialJSONFillsTheRest() throws {
        let tuned = HydrangeaSubSecondParameters(
            heartbeatMilliseconds: 50, missTolerance: 4, maxP99RTTMilliseconds: 2)
        let data = try JSONEncoder().encode(tuned)
        #expect(try JSONDecoder().decode(HydrangeaSubSecondParameters.self, from: data) == tuned)
        let partial = try JSONDecoder().decode(
            HydrangeaSubSecondParameters.self, from: Data(#"{"missTolerance":5}"#.utf8))
        #expect(partial == HydrangeaSubSecondParameters(missTolerance: 5))
        #expect(HydrangeaSubSecondParameters() == .init(
            heartbeatMilliseconds: 100, missTolerance: 3, maxP99RTTMilliseconds: 5,
            maxJitterMilliseconds: 1, qualificationWindowSeconds: 60))
    }
}

private actor ScriptedSource: HydrangeaPathSampleSource {
    var queued: [HydrangeaPathEvidence] = []
    func push(_ evidence: HydrangeaPathEvidence) { queued.append(evidence) }
    func drain() -> [HydrangeaPathEvidence] { defer { queued.removeAll() }; return queued }
}

private actor Claims {
    private(set) var count = 0
    func claimed() { count += 1 }
}

@Suite struct HydrangeaSubSecondMonitorTests {
    private let id = SessionID(rawValue: "sub-second-session")

    private func candidate() -> HydrangeaResuscitationCandidate {
        HydrangeaResuscitationCandidate(summary: WireSessionSummary(
            sessionID: id, projectID: "p", projectName: "Project", backend: .claudeCode,
            status: .running, title: "Session", branch: "nucleic/session", lastSeq: 1,
            diffStat: nil, updatedAt: epoch, ownership: .baseline(ownerDeviceID: "owner")),
            observedAt: epoch)!
    }

    private func member(_ name: String) -> HydrangeaResuscitationMember {
        .init(deviceID: name, canResuscitate: true, holdsProject: true, mirrorComplete: true,
              relayReachable: true, newestDurableSnapshotReplica: false)
    }

    private struct Rig {
        let monitor: HydrangeaResuscitationMonitor
        let clock: HydrangeaDrillVirtualClock
        let source: ScriptedSource
        let claims: Claims
    }

    /// A standby with a scripted heartbeat source. `ownerConnected` is whatever any path says,
    /// including the relay; `relay` is what the relay probe answers.
    private func rig(
        ownerConnected: Bool = false, relay: HydrangeaRelayPresenceProbeResult = .hostPresent,
        members: [String] = ["backup"], parameters: HydrangeaSubSecondParameters = .init(),
        standbyCovered: Bool = true
    ) -> Rig {
        let clock = HydrangeaDrillVirtualClock(start: epoch)
        let source = ScriptedSource()
        let claims = Claims()
        let observation = HydrangeaResuscitationObservation(
            candidate: candidate(), ownerConnected: ownerConnected, standbyCovered: standbyCovered,
            eligibility: .eligible, members: members.map(member))
        let monitor = HydrangeaResuscitationMonitor(
            localDeviceID: "backup", clock: clock.nodeClock, policy: .init(automaticProjectIDs: ["p"]),
            environment: .init(observations: { [observation] }, probe: { _ in relay }),
            subSecond: HydrangeaSubSecondDetection(parameters: parameters, source: source),
            restore: { candidate, _, validate in
                try await validate()
                await claims.claimed()
                return .claim(by: "backup", over: candidate.ownership)
            })
        return Rig(monitor: monitor, clock: clock, source: source, claims: claims)
    }

    /// Qualifies the path, ending with a reply at the clock's `now` (the epoch).
    private func qualify(_ rig: Rig) async {
        await rig.source.push(evidence(beats(from: -60, seconds: 60) + [
            HydrangeaHeartbeatSample(at: epoch, rttMilliseconds: 0.4)]))
        await rig.monitor.poll()
        await rig.monitor.drainReconstructions()
    }

    /// Polls every 100 ms, as the monitor does while a path is qualified, until `seconds` after
    /// the epoch. `answering` adds the slot's sample: an answer, a miss, or (nil) none at all.
    private func run(_ rig: Rig, until seconds: Double, answering: Bool? = nil) async {
        while rig.clock.now().timeIntervalSince(epoch) < seconds - 1e-6 {
            rig.clock.advance(by: .milliseconds(100))
            if let answering {
                await rig.source.push(evidence([HydrangeaHeartbeatSample(
                    at: rig.clock.now(), rttMilliseconds: answering ? 0.4 : nil)]))
            }
            await rig.monitor.poll()
            await rig.monitor.drainReconstructions()
        }
    }

    @Test func aQualifiedPathPromotesThreeSilentSlotsAfterTheLastReplyOnceTheRelayConfirms() async {
        let rig = rig(relay: .hostAbsent)
        await qualify(rig)
        #expect(await rig.monitor.pathQualification(for: "owner")?.isQualified == true)
        rig.clock.advance(by: .milliseconds(200))
        await rig.monitor.poll()
        await rig.monitor.drainReconstructions()
        #expect(await rig.claims.count == 0)
        rig.clock.advance(by: .milliseconds(100))
        await rig.monitor.poll()
        await rig.monitor.drainReconstructions()
        #expect(await rig.claims.count == 1)
        guard case .promoted? = await rig.monitor.states[id] else {
            Issue.record("expected promoted, got \(String(describing: await rig.monitor.states[id]))")
            return
        }
        let handoff = await rig.monitor.handoffs[id]
        #expect(handoff?.tier == .subSecond)
        #expect(handoff?.confirmation == .relayAbsent)
        #expect(abs((handoff?.detection ?? 9) - 0.3) < 1e-3)
        #expect(abs((handoff?.handoff ?? 9) - 0.3) < 1e-3)
        #expect(abs(handoff?.reconstruction ?? 9) < 1e-3)
        #expect(await rig.monitor.confirmationProbes == 1)
    }

    @Test func aLiveRelayConnectionDoesNotVetoASilentQualifiedPath() async {
        // `ownerConnected` (any path, the relay included) is not consulted on a suspect owner;
        // the relay's own answer about the room is.
        let rig = rig(ownerConnected: true, relay: .hostAbsent)
        await qualify(rig)
        rig.clock.advance(by: .milliseconds(300))
        await rig.monitor.poll()
        await rig.monitor.drainReconstructions()
        #expect(await rig.claims.count == 1)
    }

    /// B6: a relay that still sees the owner (alive, or a dead socket lingering) confirms nothing.
    /// The relay is asked every 250 ms inside the 1 s window, then the standby debounce (3 s from
    /// the suspicion) runs out on the still-silent path.
    @Test func withoutConfirmationTheSilenceWaitsOutTheStandbyDebounce() async {
        let rig = rig(relay: .hostPresent)
        await qualify(rig)
        await run(rig, until: 3.2)
        #expect(await rig.claims.count == 0)
        guard case .debouncing(let since)? = await rig.monitor.states[id] else {
            Issue.record("expected debouncing, got \(String(describing: await rig.monitor.states[id]))")
            return
        }
        #expect(abs(since.timeIntervalSince(epoch) - 0.3) < 1e-3)
        #expect(await rig.monitor.confirmationProbes == 4)
        await run(rig, until: 3.3)
        #expect(await rig.claims.count == 1)
        let handoff = await rig.monitor.handoffs[id]
        #expect(handoff?.tier == .subSecond)
        #expect(handoff?.confirmation == .debounce)
        #expect(abs((handoff?.handoff ?? 9) - 3.3) < 1e-3)
        #expect(await rig.monitor.confirmationProbes == 4)
    }

    @Test func aRelayThatCannotBeAskedIsNoSecondPathEither() async {
        let rig = rig(relay: .unreachable("no membership"))
        await qualify(rig)
        await run(rig, until: 3.2)
        #expect(await rig.claims.count == 0)
        await run(rig, until: 3.3)
        #expect(await rig.claims.count == 1)
        #expect(await rig.monitor.handoffs[id]?.confirmation == .debounce)
    }

    @Test func anUncoveredSessionWaitsTheFallbackDebounce() async {
        let rig = rig(relay: .hostPresent, standbyCovered: false)
        await qualify(rig)
        await run(rig, until: 45.2)
        #expect(await rig.claims.count == 0)
        await run(rig, until: 45.3)
        #expect(await rig.claims.count == 1)
    }

    @Test func thePathAnsweringDuringTheDebounceCallsItOff() async {
        let rig = rig(relay: .hostPresent)
        await qualify(rig)
        // A 2 s cut, sampled as the mesh's sampler records it (a miss per slot), then the path
        // answers again.
        await run(rig, until: 2, answering: false)
        await run(rig, until: 6, answering: true)
        #expect(await rig.claims.count == 0)
        #expect(await rig.monitor.confirmationProbes == 4)
        #expect(await rig.monitor.states[id] == .watching)
    }

    @Test func theConfirmationWindowAndCadenceAreConfiguration() async {
        let rig = rig(
            relay: .hostPresent,
            parameters: .init(
                confirmationWindowMilliseconds: 500, relayConfirmationIntervalMilliseconds: 100))
        await qualify(rig)
        await run(rig, until: 1.5)
        #expect(await rig.monitor.confirmationProbes == 5)
    }

    @Test func aBlipBelowTheToleranceIsNotADeath() async {
        let rig = rig()
        await qualify(rig)
        for step in 1...2 {
            rig.clock.advance(by: .milliseconds(100))
            await rig.source.push(evidence([HydrangeaHeartbeatSample(
                at: epoch.addingTimeInterval(Double(step) * 0.1), rttMilliseconds: nil)]))
            await rig.monitor.poll()
            await rig.monitor.drainReconstructions()
        }
        rig.clock.advance(by: .milliseconds(100))
        await rig.source.push(evidence([HydrangeaHeartbeatSample(
            at: epoch.addingTimeInterval(0.3), rttMilliseconds: 0.4)]))
        await rig.monitor.poll()
        rig.clock.advance(by: .milliseconds(100))
        await rig.source.push(evidence([HydrangeaHeartbeatSample(
            at: epoch.addingTimeInterval(0.4), rttMilliseconds: 0.4)]))
        await rig.monitor.poll()
        await rig.monitor.drainReconstructions()
        #expect(await rig.claims.count == 0)
    }

    @Test func anUnqualifiedPathFallsBackToTheGeneralTier() async {
        let rig = rig()
        // Only ten seconds of history: not qualified.
        await rig.source.push(evidence(beats(from: -10, seconds: 10)))
        await rig.monitor.poll()
        #expect(await rig.monitor.pathQualification(for: "owner")?.isQualified == false)
        rig.clock.advance(by: .seconds(2))
        await rig.monitor.poll()
        await rig.monitor.drainReconstructions()
        #expect(await rig.claims.count == 0)
    }

    @Test func aPathWhoseOwnerLeftACGetsNoFastTakeover() async {
        let rig = rig()
        await qualify(rig)
        await rig.source.push(evidence([], peer: .battery))
        await rig.monitor.poll()
        rig.clock.advance(by: .seconds(1))
        await rig.monitor.poll()
        await rig.monitor.drainReconstructions()
        #expect(await rig.claims.count == 0)
    }

    @Test func onlyTheDeterministicWinnerActs() async {
        let rig = rig(members: ["aardvark", "backup"])
        await qualify(rig)
        rig.clock.advance(by: .milliseconds(300))
        await rig.monitor.poll()
        await rig.monitor.drainReconstructions()
        #expect(await rig.claims.count == 0)
        guard case .electing(let winner, _)? = await rig.monitor.states[id] else {
            Issue.record("expected electing"); return
        }
        #expect(winner == "aardvark")
    }

    @Test func aLowerToleranceMakesAnEagerDetector() async {
        let rig = rig(relay: .hostAbsent, parameters: .init(missTolerance: 1))
        await qualify(rig)
        rig.clock.advance(by: .milliseconds(100))
        await rig.monitor.poll()
        await rig.monitor.drainReconstructions()
        #expect(await rig.claims.count == 1)
    }

    @Test func theMonitorPollsAtTheHeartbeatPeriodOnlyWhileAPathIsQualified() async {
        let rig = rig()
        let idle: Duration = await rig.monitor.pollDelay()
        #expect(idle == .milliseconds(250))
        await qualify(rig)
        let armed: Duration = await rig.monitor.pollDelay()
        #expect(armed == .milliseconds(100))
    }
}

@Suite struct HydrangeaHeartbeatSamplerTests {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = epoch
        func now() -> Date { lock.lock(); defer { lock.unlock() }; return value }
        func advance(_ seconds: Double) { lock.lock(); value.addTimeInterval(seconds); lock.unlock() }
    }

    private func sampler(_ hub: PathHeartbeatHub, _ clock: Clock) -> PathHeartbeatSampler {
        PathHeartbeatSampler(deviceID: "owner", hub: hub, now: { clock.now() }, sendPing: {})
    }

    @Test func answersBecomeSamplesAndSilencesBecomeMissesOneSlotLater() async {
        let hub = PathHeartbeatHub()
        let clock = Clock()
        let sampler = sampler(hub, clock)
        await sampler.tick()
        sampler.pong(rtt: .microseconds(420))
        clock.advance(0.1)
        await sampler.tick()   // slot 2 pinged, nothing missed
        clock.advance(0.1)
        await sampler.tick()   // slot 2 never answered
        let drained = hub.drain()
        #expect(drained.samples.map(\.rttMilliseconds) == [0.42, nil])
        #expect(drained.samples[1].at == epoch.addingTimeInterval(0.2))
        #expect(drained.direct == ["owner": true])
    }

    @Test func aLateAnswerToASlotAlreadyCountedAsMissedIsNotCountedTwice() async {
        let hub = PathHeartbeatHub()
        let clock = Clock()
        let sampler = sampler(hub, clock)
        await sampler.tick()
        clock.advance(0.1)
        await sampler.tick()           // slot 1 missed
        sampler.pong(rtt: .milliseconds(130))   // answers slot 1, late
        sampler.pong(rtt: .milliseconds(1))     // answers slot 2
        let samples = hub.drain().samples
        #expect(samples.map(\.rttMilliseconds) == [nil, 1.0])
    }

    @Test func aPongWithNothingInFlightIsIgnored() {
        let hub = PathHeartbeatHub()
        sampler(hub, Clock()).pong(rtt: .milliseconds(1))
        #expect(hub.drain().samples.isEmpty)
    }

    @Test func theHubRemembersWhetherAPeerWasLastReachedDirectlyAndIsBounded() {
        let hub = PathHeartbeatHub(capacity: 3)
        hub.setDirect("owner", true)
        hub.setDirect("owner", false)
        for index in 0..<5 {
            hub.record(PathHeartbeatSample(deviceID: "owner", at: epoch, rttMilliseconds: Double(index)))
        }
        let drained = hub.drain()
        #expect(drained.samples.map(\.rttMilliseconds) == [2, 3, 4])
        #expect(drained.direct == ["owner": false])
        #expect(hub.drain().samples.isEmpty)
        #expect(hub.drain().direct == ["owner": false])
    }

    @Test func theMeshSourceTurnsHubSamplesAndPresencePowerIntoEvidence() async {
        let hub = PathHeartbeatHub()
        hub.record(PathHeartbeatSample(deviceID: "owner", at: epoch, rttMilliseconds: 0.5))
        hub.record(PathHeartbeatSample(deviceID: "owner", at: epoch.addingTimeInterval(0.1), rttMilliseconds: nil))
        let source = HydrangeaMeshPathSampleSource(
            hub: hub, localPower: { .ac }, peerPower: { $0 == "owner" ? .battery : nil })
        let result = await source.drain()
        #expect(result.count == 1)
        #expect(result[0].peerDeviceID == "owner")
        #expect(result[0].samples.map(\.rttMilliseconds) == [0.5, nil])
        #expect(result[0].localPower == .ac)
        #expect(result[0].peerPower == .battery)
        #expect(result[0].direct)
    }
}
