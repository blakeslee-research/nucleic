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

}

