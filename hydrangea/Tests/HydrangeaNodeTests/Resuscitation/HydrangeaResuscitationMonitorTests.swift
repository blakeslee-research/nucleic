import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity
import HydrangeaTransfer
@testable import HydrangeaNode

private actor MonitorEvidence {
    var observation: HydrangeaResuscitationObservation
    var presence: HydrangeaRelayPresenceProbeResult = .hostAbsent
    private(set) var claims = 0
    init(_ observation: HydrangeaResuscitationObservation) { self.observation = observation }
    func snapshot() -> [HydrangeaResuscitationObservation] { [observation] }
    func probe() -> HydrangeaRelayPresenceProbeResult { presence }
    func connected(_ connected: Bool) { observation.ownerConnected = connected }
    func relay(_ presence: HydrangeaRelayPresenceProbeResult) { self.presence = presence }
    func claimed() { claims += 1 }
}

@Suite struct HydrangeaResuscitationMonitorTests {
    private let epoch = Date(timeIntervalSince1970: 1_800_000_000)
    private let id = SessionID(rawValue: "monitor-session")

    private func candidate(branch: String = "nucleic/session", lastSeq: UInt64 = 1) -> HydrangeaResuscitationCandidate {
        HydrangeaResuscitationCandidate(summary: WireSessionSummary(
            sessionID: id, projectID: "p", projectName: "Project", backend: .claudeCode,
            status: .running, title: "Session", branch: branch, lastSeq: lastSeq,
            diffStat: nil, updatedAt: epoch, ownership: .baseline(ownerDeviceID: "original")),
            observedAt: epoch)!
    }

    private func member(_ name: String, snapshot: Bool = false) -> HydrangeaResuscitationMember {
        .init(deviceID: name, canResuscitate: true, holdsProject: true, mirrorComplete: true,
              relayReachable: true, newestDurableSnapshotReplica: snapshot)
    }

    private func fixture(standby: Bool = true, enabled: Bool = true)
        -> (HydrangeaResuscitationMonitor, HydrangeaDrillVirtualClock, MonitorEvidence) {
        let clock = HydrangeaDrillVirtualClock(start: epoch)
        let evidence = MonitorEvidence(.init(candidate: candidate(), ownerConnected: false,
            standbyCovered: standby, eligibility: .eligible, members: [member("backup")]))
        let monitor = HydrangeaResuscitationMonitor(localDeviceID: "backup", clock: clock.nodeClock,
            policy: .init(automaticProjectIDs: enabled ? ["p"] : []),
            environment: .init(observations: { await evidence.snapshot() },
                               probe: { _ in await evidence.probe() }),
            restore: { candidate, _, validate in
                try await validate()
                await evidence.claimed()
                return .claim(by: "backup", over: candidate.ownership)
            })
        return (monitor, clock, evidence)
    }

    @Test func relayPresentOrAnyLiveConnectionVetoesSeizure() async {
        let (monitor, clock, evidence) = fixture()
        await evidence.relay(.hostPresent)
        await monitor.poll()
        await monitor.drainReconstructions()
        clock.advance(by: .seconds(90))
        await monitor.poll()
        await monitor.drainReconstructions()
        #expect(await evidence.claims == 0)
        await evidence.relay(.hostAbsent)
        await evidence.connected(true)
        await monitor.poll()
        await monitor.drainReconstructions()
        clock.advance(by: .seconds(90))
        await monitor.poll()
        await monitor.drainReconstructions()
        #expect(await evidence.claims == 0)
    }

    @Test func realReconstructionClaimsOnceAndReturningOriginalDiscardsItsOutput() async throws {
        let clock = HydrangeaDrillVirtualClock(start: epoch)
        let rows = DrillOwnershipStore()
        let originalRows = DrillOwnershipStore(localDeviceID: "original")
        let candidate = candidate()
        await originalRows.seed(id, candidate.ownership)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("monitor-cas-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let ports = DrillResuscitationPorts(root: root, deviceID: "backup", ownership: rows)
        await ports.update([.init(candidate: candidate, ownerConnected: false, standbyCovered: true,
            eligibility: .eligible, members: [member("backup")])], presence: ["original": .hostAbsent])
        let monitor = HydrangeaResuscitationMonitor(localDeviceID: "backup", clock: clock.nodeClock,
            policy: .init(automaticProjectIDs: ["p"]),
            environment: .init(observations: { await ports.snapshot() }, probe: { await ports.probe($0) }),
            resuscitator: ports.resuscitator(clock: clock.nodeClock), activation: ports)
        await monitor.poll()
        await monitor.drainReconstructions()
        clock.advance(by: .seconds(3))
        await monitor.poll()
        await monitor.drainReconstructions()
        clock.advance(by: .milliseconds(500))
        await monitor.poll()
        await monitor.drainReconstructions()
        let winner = try #require(try await rows.sessionOwnership(id: id))
        #expect(winner == .init(ownerDeviceID: "backup", generation: 2))
        #expect(await ports.activations.count == 1)
        let activation = try #require(await ports.activations.first)
        #expect(FileManager.default.fileExists(atPath: activation.manifest.transcriptURL.path))
        #expect(try String(contentsOf: activation.manifest.worktree.path.appendingPathComponent("dirty.txt"),
                           encoding: .utf8) == "restored shard contents")
        #expect(try await ports.activateResuscitation(activation, expectedOwner: candidate.ownership,
                                                     claimingOwner: winner) == false)
        let original = HydrangeaSessionFence(localDeviceID: "original", persistence: originalRows,
                                             now: clock.nodeClock.now)
        #expect(try await original.observe(sessionID: id, winner) == .superseded(winner))
        #expect(await originalRows.tombstone(id) == "backup")
        // The writer checks the fence before accepting its post-claim output; no merge occurs.
        var acceptedPostClaimOutput: [String] = []
        if try await original.mayRun(sessionID: id) { acceptedPostClaimOutput.append("stale output") }
        #expect(acceptedPostClaimOutput.isEmpty)
        #expect(try await originalRows.sessionOwnership(id: id)?.ownerDeviceID == "backup")
        let relaunched = HydrangeaSessionFence(localDeviceID: "original", persistence: originalRows)
        #expect(try await relaunched.mayRun(sessionID: id) == false)
        await monitor.poll()
        await monitor.drainReconstructions()
        #expect(await ports.activations.count == 1)
    }

    @Test func transferDuringStagingWinsAndTheStaleRescueDiscardsItsFiles() async throws {
        let clock = HydrangeaDrillVirtualClock(start: epoch)
        let rows = DrillOwnershipStore()
        let candidate = candidate()
        await rows.seed(id, candidate.ownership)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("monitor-race-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let ports = DrillResuscitationPorts(root: root, deviceID: "backup", ownership: rows)
        await ports.update([], presence: ["original": .hostAbsent])
        let moved = SessionOwnership(ownerDeviceID: "transfer-destination", generation: 2)
        let resuscitator = ports.resuscitator(clock: clock.nodeClock, onRestore: {
            await rows.seed(candidate.sessionID, moved)
        })
        await #expect(throws: HydrangeaResuscitationError.ownershipChanged) {
            _ = try await resuscitator.resuscitateAutomatically(
                candidate, activation: ports, claimAuthority: HydrangeaTransferClaimAuthority(),
                validate: {})
        }
        #expect(try await rows.sessionOwnership(id: id) == moved)
        #expect(await ports.activations.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("worktrees/session").path))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("transcripts/\(id.rawValue)").path))
    }

    @Test func automaticRestoreRechecksMirrorCoverageAndRejectsUnsafePaths() async throws {
        let clock = HydrangeaDrillVirtualClock(start: epoch)
        let rows = DrillOwnershipStore()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("monitor-invalid-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let ports = DrillResuscitationPorts(root: root, deviceID: "backup", ownership: rows)
        await ports.update([], presence: ["original": .hostAbsent])
        let resuscitator = ports.resuscitator(clock: clock.nodeClock)
        await #expect(throws: HydrangeaResuscitationError.invalidCandidate) {
            _ = try await resuscitator.resuscitateAutomatically(
                candidate(branch: "nucleic/../../escape"), activation: ports, validate: {})
        }
        await #expect(throws: HydrangeaResuscitationError.noMirroredTranscript) {
            _ = try await resuscitator.resuscitateAutomatically(
                candidate(lastSeq: 2), activation: ports, validate: {})
        }
        #expect(await ports.activations.isEmpty)
    }

}
