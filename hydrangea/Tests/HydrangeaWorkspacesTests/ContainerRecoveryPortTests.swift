import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// An engine with a retained emergency lane, the way the container manager sees one (C1 W5): only
/// the lane is real; the rest of the container protocol is inert.
private actor LaneEngine: ContainerEmergencyLane {
    let live = ContainerEmergencyGeneration(generation: 3, handleID: UUID())
    private(set) var retired: [ContainerEmergencyGeneration] = []
    private var stopSubscribers: [AsyncStream<ContainerVMStopEvent>.Continuation] = []

    func unexpectedStops() -> AsyncStream<ContainerVMStopEvent> {
        let (stream, continuation) = AsyncStream<ContainerVMStopEvent>.makeStream()
        stopSubscribers.append(continuation)
        return stream
    }

    /// Publish a stop of the live generation the way the Darwin engine does once it has retired it.
    func publishStop(reason: String, acknowledge: @escaping @Sendable () -> Void) -> Int {
        let event = ContainerVMStopEvent(
            containerName: "box", generation: live, reason: reason, occurredAt: Date(),
            acknowledge: acknowledge)
        stopSubscribers.forEach { $0.yield(event) }
        return stopSubscribers.count
    }

    nonisolated var kind: WorkspaceEngineKind { "test.lane" }
    func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
    func reconcileDisk(keep: WorkspaceKeepSet) async {}
    func reclaimMemoryNow() async {}
    func stopAllForRelocation() async {}
    func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        WorkspaceStarted(name: spec.name, hostGateway: nil, generation: live.generation)
    }
    func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        throw CancellationError()
    }
    func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
        async -> (exitCode: Int32, output: String)?
    { nil }
    func stop(name: String) async {}
    func restart(name: String) async -> Bool { true }
    func remove(name: String) async -> Bool { true }
    func isRunning(_ name: String) async -> Bool { true }
    func containerExists(_ name: String) async -> Bool { true }
    func list() async -> [String] { [] }
    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? { nil }
    func currentDownloadProgress() async -> WorkspaceDownloadProgress? { nil }
    func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe { .responsive }
    func resetNetwork() async {}
    func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
        WorkspaceExitDiagnosis(running: true, oomKills: nil, sample: nil)
    }
    func removeDefaultRootfs() async {}
    func prefetchDefaultImage() async {}
    func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus { .upToDate }

    nonisolated func emergencyGeneration(name: String) -> ContainerEmergencyGeneration? {
        name == "box" ? live : nil
    }
    nonisolated func freshChannelPing(
        name: String, generation: ContainerEmergencyGeneration, deadline: Duration
    ) async -> FreshChannelPingResult {
        generation == live ? .failed("silent") : .staleGeneration
    }
    nonisolated func requestEmergencyStop(name: String, generation: ContainerEmergencyGeneration)
        -> Bool
    { generation == live }
    nonisolated func waitForEmergencyStop(
        name: String, generation: ContainerEmergencyGeneration, deadline: ContinuousClock.Instant
    ) async -> Bool { generation == live }
    func retireEmergencyGeneration(
        name: String, generation: ContainerEmergencyGeneration, force: Bool
    ) -> Bool {
        retired.append(generation)
        return generation == live
    }
}

@Suite("Container recovery ports (C1 W5)")
struct ContainerRecoveryPortTests {
    @Test("an unexpected VM stop tells every attached run it may retry, then acknowledges")
    func unexpectedStopReachesAttachedRuns() async throws {
        let engine = LaneEngine()
        let naming = WorkspaceNaming(
            prefix: "acme", channelSuffix: "-beta",
            nonReleaseSuffixes: ["-local", "-canary", "-beta", "-rc"])
        let manager = ContainerWorkspaceManager(
            engine: engine, naming: naming, policy: { WorkspacePolicy() })
        let (outcomes, delivered) = AsyncStream<ContainerRestartOutcome>.makeStream()
        var registrations: [ContainerAttachedRunRegistration] = []
        for session in ["S1", "S2"] {
            let registration = try #require(
                await manager.registerContainerAttachedRun(
                    sessionID: SessionID(rawValue: session), containerName: "box",
                    deliverRestartOutcome: { delivered.yield($0) }))
            registrations.append(registration)
        }

        let (acks, acknowledged) = AsyncStream<Void>.makeStream()
        let subscribers = await engine.publishStop(
            reason: "Virtualization stopped the VM with an error") { acknowledged.yield() }
        #expect(subscribers == 1)

        var received: [ContainerRestartOutcome] = []
        for await outcome in outcomes {
            received.append(outcome)
            if received.count == 2 { break }
        }
        #expect(Set(received.map(\.registrationID)) == Set(registrations.map(\.id)))
        let live = await engine.live
        for outcome in received {
            #expect(outcome.containerName == "box")
            #expect(outcome.generation == live.generation && outcome.handleID == live.handleID)
            #expect(outcome.activityEpoch == nil)
            #expect(outcome.message.contains("stopped unexpectedly"))
            #expect(outcome.message.contains("every session running in it (2)"))
            #expect(outcome.message.contains("safe to retry"))
            #expect(outcome.message.contains("Virtualization stopped the VM with an error"))
        }
        var ackIterator = acks.makeAsyncIterator()
        _ = await ackIterator.next()

        // The dead generation's runs are gone: unregistering is a no-op, and a second stop report
        // for the same generation delivers nothing but is still acknowledged.
        await manager.unregisterContainerAttachedRun(registrations[0])
        _ = await engine.publishStop(reason: "again") { acknowledged.yield() }
        _ = await ackIterator.next()
        delivered.finish()
        var late = 0
        for await _ in outcomes { late += 1 }
        #expect(late == 0)
    }

}

// MARK: - Cross-session silence verdict: probe first (2026-11-11)

/// How the scripted engine answers its fresh-channel ping, and how often it was asked.
private final class PingScript: @unchecked Sendable {
    /// `wedged`: the ping ignores cancellation, as a call stuck in a stalled guest would, until the
    /// test calls ``release()`` (or 30 seconds pass), so no wedged ping outlives its test.
    enum Mode { case responsive, failing, hanging, wedged }
    private let lock = NSLock()
    private let modes: [Mode]
    private var asked = 0
    private var isReleased = false
    init(_ mode: Mode) { modes = [mode] }
    /// One mode per ping, in order; the last one repeats once the list runs out.
    init(sequence: [Mode]) { modes = sequence.isEmpty ? [.responsive] : sequence }
    func next() -> Mode {
        lock.withLock {
            asked += 1
            return modes[min(asked, modes.count) - 1]
        }
    }
    var calls: Int { lock.withLock { asked } }
    func release() { lock.withLock { isReleased = true } }
    var released: Bool { lock.withLock { isReleased } }
}

private final class SilenceRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storedOutcomes: [ContainerRestartOutcome] = []
    private var storedLines: [String] = []
    func record(_ outcome: ContainerRestartOutcome) { lock.withLock { storedOutcomes.append(outcome) } }
    func record(line: String) { lock.withLock { storedLines.append(line) } }
    var outcomes: [ContainerRestartOutcome] { lock.withLock { storedOutcomes } }
    func lines(containing text: String) -> [String] {
        lock.withLock { storedLines.filter { $0.contains(text) } }
    }
}

/// Whether a run's exhaustion is still the current one, the way the activity publisher reports it.
private final class LiveEpoch: @unchecked Sendable {
    private let lock = NSLock()
    private var live = true
    func begin() { lock.withLock { live = true } }
    func end() { lock.withLock { live = false } }
    var isLive: Bool { lock.withLock { live } }
}

private actor ScriptedLaneEngine: ContainerEmergencyLane {
    let live = ContainerEmergencyGeneration(generation: 7, handleID: UUID())
    let script: PingScript
    init(script: PingScript) { self.script = script }

    func unexpectedStops() -> AsyncStream<ContainerVMStopEvent> {
        AsyncStream<ContainerVMStopEvent>.makeStream().stream
    }

    nonisolated var kind: WorkspaceEngineKind { "test.scripted-lane" }
    func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
    func reconcileDisk(keep: WorkspaceKeepSet) async {}
    func reclaimMemoryNow() async {}
    func stopAllForRelocation() async {}
    func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        WorkspaceStarted(name: spec.name, hostGateway: nil, generation: live.generation)
    }
    func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        throw CancellationError()
    }
    func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
        async -> (exitCode: Int32, output: String)?
    { nil }
    func stop(name: String) async {}
    func restart(name: String) async -> Bool { true }
    func remove(name: String) async -> Bool { true }
    func isRunning(_ name: String) async -> Bool { true }
    func containerExists(_ name: String) async -> Bool { true }
    func list() async -> [String] { [] }
    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? { nil }
    func currentDownloadProgress() async -> WorkspaceDownloadProgress? { nil }
    func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe { .responsive }
    func resetNetwork() async {}
    func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
        WorkspaceExitDiagnosis(running: true, oomKills: nil, sample: nil)
    }
    func removeDefaultRootfs() async {}
    func prefetchDefaultImage() async {}
    func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus { .upToDate }

    nonisolated func emergencyGeneration(name: String) -> ContainerEmergencyGeneration? {
        name == "box" ? live : nil
    }
    nonisolated func freshChannelPing(
        name: String, generation: ContainerEmergencyGeneration, deadline: Duration
    ) async -> FreshChannelPingResult {
        guard generation == live else { return .staleGeneration }
        switch script.next() {
        case .responsive: return .responsive
        case .failing: return .failed("scripted failure")
        case .hanging:
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            return .failed("cancelled")
        case .wedged:
            // A detached wait is not cancelled with the probe attempt, so the attempt's timeout
            // cannot end it; only the test's release (or the 30-second cap) does.
            let script = self.script
            await Task.detached {
                for _ in 0..<600 where !script.released {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }.value
            return .failed("wedged")
        }
    }
    nonisolated func requestEmergencyStop(name: String, generation: ContainerEmergencyGeneration)
        -> Bool
    { generation == live }
    nonisolated func waitForEmergencyStop(
        name: String, generation: ContainerEmergencyGeneration, deadline: ContinuousClock.Instant
    ) async -> Bool { generation == live }
    func retireEmergencyGeneration(
        name: String, generation: ContainerEmergencyGeneration, force: Bool
    ) -> Bool { generation == live }
}

private struct SilenceRun {
    let registration: ContainerAttachedRunRegistration
    let epoch = LiveEpoch()
}

private struct SilenceBench {
    let manager: ContainerWorkspaceManager
    let script: PingScript
    let recorder = SilenceRecorder()

    init(_ mode: PingScript.Mode) { self.init(script: PingScript(mode)) }

    /// One ping mode per call, in order (see ``PingScript/init(sequence:)``).
    init(sequence: [PingScript.Mode]) { self.init(script: PingScript(sequence: sequence)) }

    init(script: PingScript) {
        self.script = script
        let recorder = self.recorder
        manager = ContainerWorkspaceManager(
            engine: ScriptedLaneEngine(script: script),
            naming: WorkspaceNaming(
                prefix: "acme", channelSuffix: "-beta",
                nonReleaseSuffixes: ["-local", "-canary", "-beta", "-rc"]),
            policy: { WorkspacePolicy() },
            log: WorkspaceLog { _, line in recorder.record(line: line) })
    }

    func attach(_ count: Int) async throws -> [SilenceRun] {
        var runs: [SilenceRun] = []
        for index in 0..<count {
            let recorder = self.recorder
            let registration = try #require(
                await manager.registerContainerAttachedRun(
                    sessionID: SessionID(rawValue: "S\(index)"), containerName: "box",
                    deliverRestartOutcome: { recorder.record($0) }))
            runs.append(SilenceRun(registration: registration))
        }
        return runs
    }

    static func activity(epoch: UInt64, onset: UInt64) -> ContainerTurnActivityRecord {
        ContainerTurnActivityRecord(
            activityEpoch: epoch, rawOutputAtNanos: nil, decodedEventAtNanos: nil,
            pendingControlAtNanos: nil, modelStreamOpenAtNanos: onset, lastEvent: .modelStreamOpen,
            expectedActivity: .modelStreamOpen, silenceOnsetNanos: onset,
            leaseExhaustedAtNanos: onset &+ 90_000_000_000)
    }

    func exhaust(_ run: SilenceRun, epoch: UInt64 = 1, onset: UInt64) async {
        let live = run.epoch
        live.begin()
        await manager.expectedActivityLeaseExhausted(
            registration: run.registration, activity: Self.activity(epoch: epoch, onset: onset),
            isCurrentEpoch: { live.isLive })
    }

    func resume(_ run: SilenceRun, epoch: UInt64 = 2) async {
        run.epoch.end()
        await manager.expectedActivityLeaseResumed(run.registration, activityEpoch: epoch)
    }

    /// Three exhaustions with onsets `spacing` nanoseconds apart; the third carries the verdict.
    func exhaustTogether(_ runs: ArraySlice<SilenceRun>, from onset: UInt64, epoch: UInt64 = 1) async {
        var next = onset
        for run in runs {
            await exhaust(run, epoch: epoch, onset: next)
            next += 1_000_000_000
        }
    }
}

@Suite("Cross-session silence verdict probes before it stops anything")
struct CrossSessionSilenceProbeTests {
    @Test("a probed-healthy run still silent past the long bound is stopped alone",
          .timeLimit(.minutes(1)))
    func longBoundStopsOnlyTheStillSilentRun() async throws {
        let bench = SilenceBench(.responsive)
        let runs = try await bench.attach(3)
        // Onsets chosen so the long bound falls about a second from now. Wrapping arithmetic keeps
        // this valid on a host whose uptime is shorter than the bound itself.
        let onset = DispatchTime.now().uptimeNanoseconds
            &- 20 * 60 * 1_000_000_000 &+ 1_000_000_000
        await bench.exhaustTogether(runs[...], from: onset)
        #expect(bench.recorder.outcomes.isEmpty)

        // The third run makes progress before the bound; the other two stay silent.
        await bench.resume(runs[2])
        for _ in 0..<100 where bench.recorder.outcomes.count < 2 {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try await Task.sleep(nanoseconds: 300_000_000)

        let outcomes = bench.recorder.outcomes
        #expect(outcomes.count == 2)
        #expect(Set(outcomes.map(\.registrationID)) == Set(runs[0..<2].map(\.registration.id)))
        for outcome in outcomes { #expect(outcome.message.contains("20 minutes")) }
        #expect(bench.recorder.lines(containing: "activity_lease long_bound_elapsed").count == 2)
        #expect(bench.script.calls == 1)
    }

    /// Poll `condition` every 50 ms for at most `seconds`.
    private static func waitUntil(seconds: Int = 25, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private static let twentyMinutes: UInt64 = 20 * 60 * 1_000_000_000
}
