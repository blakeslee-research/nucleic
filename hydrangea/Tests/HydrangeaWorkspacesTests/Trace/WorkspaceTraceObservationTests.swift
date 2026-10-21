import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// A recording ingest port, with a switch for the trace and an optional stall.
private final class FakeIngestPort: WorkspaceTraceIngestPort, @unchecked Sendable {
    private let lock = NSLock()
    private var enabled: Bool
    private var batches: [[HydrangeaTraceObservation]] = []
    private var blocking = false
    private var entered = false

    init(enabled: Bool = true) { self.enabled = enabled }

    var isTraceEnabled: Bool { lock.withLock { enabled } }
    func setEnabled(_ value: Bool) { lock.withLock { enabled = value } }
    var observations: [HydrangeaTraceObservation] { lock.withLock { batches.flatMap { $0 } } }
    func block() { lock.withLock { blocking = true } }
    func release() { lock.withLock { blocking = false } }
    var hasEntered: Bool { lock.withLock { entered } }

    func ingest(_ batch: [HydrangeaTraceObservation]) {
        lock.withLock { entered = true }
        // A stalled node: the drain waits here, so the sink's queue fills behind it.
        while lock.withLock({ blocking }) { Thread.sleep(forTimeInterval: 0.001) }
        lock.withLock { batches.append(batch) }
    }
}

private struct InertHandle: ProcessHandle {
    let pid: Int32
    var stdoutLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var stderrLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var processID: Int32 { pid }
    func writeLine(_ data: Data) throws {}
    func closeStdin() {}
    func sendSignal(_ sig: Int32) {}
    func wait() async -> Int32 { 0 }
}

/// A container engine that reports through the observer exactly as the real engines do: an
/// attributed exec once it runs, a stop once the instance is gone.
private actor ObservingFakeEngine: ContainerWorkspaceEngine {
    nonisolated let kind: WorkspaceEngineKind = "test.observing"
    nonisolated let observer: WorkspaceEngineObserver
    private let kernelReports: Bool
    private var running: Set<String> = []
    private var nextPid: Int32 = 100

    init(kernelReports: Bool = false, nowMs: @escaping @Sendable () -> UInt64) {
        observer = WorkspaceEngineObserver(nowMs: nowMs)
        self.kernelReports = kernelReports
    }

    func setObservationSink(_ sink: (any WorkspaceObservationSink)?) async {
        observer.setSink(sink)
    }

    func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
    func reconcileDisk(keep: WorkspaceKeepSet) async {}
    func reclaimMemoryNow() async {}
    func stopAllForRelocation() async { running.removeAll() }
    func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        running.insert(spec.name)
        return WorkspaceStarted(name: spec.name, hostGateway: nil, generation: 3)
    }
    func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        nextPid += 1
        observer.execStarted(
            container: name, generation: 3, execID: "exec-\(nextPid)", exec: exec, pid: nextPid,
            kernelReports: kernelReports)
        return InertHandle(pid: nextPid)
    }
    func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
        async -> (exitCode: Int32, output: String)? { nil }
    func stop(name: String) async {
        guard running.remove(name) != nil else { return }
        observer.containerStopped(container: name, generation: 3)
    }
    func restart(name: String) async -> Bool { false }
    func remove(name: String) async -> Bool { running.remove(name) != nil }
    func isRunning(_ name: String) async -> Bool { running.contains(name) }
    func containerExists(_ name: String) async -> Bool { running.contains(name) }
    func list() async -> [String] { running.sorted() }
    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? { nil }
    func currentDownloadProgress() async -> WorkspaceDownloadProgress? { nil }
    func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe { .responsive }
    func resetNetwork() async {}
    func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
        WorkspaceExitDiagnosis(running: running.contains(name), oomKills: nil, sample: nil)
    }
    func removeDefaultRootfs() async {}
    func prefetchDefaultImage() async {}
    func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus { .upToDate }
}

/// C1 E1: the engines' observations as the trace takes them (hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §6).
@Suite("Workspace engine observations")
struct WorkspaceTraceObservationTests {
    private let session = SessionID(rawValue: "obs-a")
    private let other = SessionID(rawValue: "obs-b")
    private let spec = ContainerSpec(
        name: "box", image: "img", mounts: [], workdir: "/w", env: [:], idleTimeout: 60,
        agentHomeStaging: "/s", agentHomeWritable: "/h")

    private func exec(_ argv: [String], for session: SessionID?, attempt: String? = nil)
        -> WorkspaceExec
    {
        WorkspaceExec(
            argv: argv, workdir: "/w",
            attribution: session.map { WorkspaceExecAttribution(sessionID: $0, spawnAttemptID: attempt) })
    }

    private func records(_ observations: [HydrangeaTraceObservation])
        -> [(container: String, generation: String, record: HydrangeaTraceKernelRecord, atMs: UInt64)]
    {
        observations.flatMap { observation -> [(String, String, HydrangeaTraceKernelRecord, UInt64)] in
            guard case .kernel(let container, let generation, let records, let atMs) = observation
            else { return [] }
            return records.map { (container, generation, $0, atMs) }
        }.map { (container: $0.0, generation: $0.1, record: $0.2, atMs: $0.3) }
    }

    // MARK: Process

    @Test("an attributed exec reaches the port as a kernel exec record filed under its session")
    func execIsAttributedToItsSession() async throws {
        let port = FakeIngestPort()
        let sink = WorkspaceTraceSink(port: port)
        let engine = ObservingFakeEngine(nowMs: { 1_790_000_000_500 })
        await engine.setObservationSink(sink)
        _ = try await engine.ensureRunning(spec)
        _ = try await engine.exec("box", exec(["/usr/bin/git", "status"], for: session))
        await sink.quiesce()

        let seen = records(port.observations)
        #expect(seen.count == 1)
        let one = try #require(seen.first)
        #expect(one.container == "box" && one.generation == "engine:3" && one.atMs == 1_790_000_000_500)
        #expect(one.record.type == .known(.exec) && one.record.sessions == [session])
        #expect(one.record.path == "/usr/bin/git" && one.record.comm == "git")
        #expect(one.record.pid == 101 && one.record.seq == 1 && one.record.action == "observed")
        #expect(sink.readout.delivered == 1 && sink.readout.status == .active)
    }

    @Test("a maintenance exec is never reported")
    func maintenanceExecIsSilent() async throws {
        let port = FakeIngestPort()
        let sink = WorkspaceTraceSink(port: port)
        let engine = ObservingFakeEngine(nowMs: { 1 })
        await engine.setObservationSink(sink)
        _ = try await engine.exec("box", .maintenance(argv: ["true"]))
        await sink.quiesce()
        #expect(port.observations.isEmpty)
    }

    @Test("the engine's sequence counts per container, and separate sessions stay separate")
    func sequencePerContainer() async throws {
        let port = FakeIngestPort()
        let sink = WorkspaceTraceSink(port: port)
        let engine = ObservingFakeEngine(nowMs: { 5 })
        await engine.setObservationSink(sink)
        _ = try await engine.exec("box", exec(["a"], for: session))
        _ = try await engine.exec("box", exec(["b"], for: other))
        _ = try await engine.exec("box2", exec(["c"], for: session))
        await sink.quiesce()
        let seen = records(port.observations)
        #expect(seen.map(\.record.seq) == [1, 2, 1])
        #expect(seen.map(\.record.sessions) == [[session], [other], [session]])
    }

    @Test("an exec the guest's gate reports itself is held back and counted")
    func gatedExecIsNotDoubled() async throws {
        let port = FakeIngestPort()
        let sink = WorkspaceTraceSink(port: port)
        let engine = ObservingFakeEngine(kernelReports: true, nowMs: { 5 })
        await engine.setObservationSink(sink)
        _ = try await engine.exec("box", exec(["ls"], for: session))
        await sink.quiesce()
        #expect(port.observations.isEmpty)
        #expect(engine.observer.counters.suppressedKernelReported == 1)
    }

    @Test("the exec carries the agent runtime flag and no sink means no work")
    func noSinkIsFree() async throws {
        let engine = ObservingFakeEngine(nowMs: { 5 })
        _ = try await engine.exec("box", exec(["claude"], for: session, attempt: "attempt-1"))
        #expect(!engine.observer.hasSink && engine.observer.counters.mapped == 0)
        var mapper = WorkspaceObservationMapper()
        let mapped = mapper.map(.execStarted(WorkspaceObservedExec(
            container: "box", generation: nil, execID: "e", sessionID: session, argv: ["claude"],
            pid: nil, agentRuntime: true, atMs: 9)))
        #expect(records(mapped).first?.generation == "engine:0" && records(mapped).first?.record.pid == 0)
    }

    // MARK: Stop

    @Test("a stop records coverage none for every session that ran an exec there, once")
    func stopEndsCoverage() async throws {
        let port = FakeIngestPort()
        let sink = WorkspaceTraceSink(port: port)
        let engine = ObservingFakeEngine(nowMs: { 7 })
        await engine.setObservationSink(sink)
        _ = try await engine.ensureRunning(spec)
        _ = try await engine.exec("box", exec(["a"], for: session))
        _ = try await engine.exec("box", exec(["b"], for: other))
        await engine.stop(name: "box")
        await engine.stop(name: "box")
        await sink.quiesce()

        let environments = port.observations.compactMap { observation -> (SessionID, HydrangeaTraceEnvironment)? in
            guard case .environment(let id, let environment, _) = observation else { return nil }
            return (id, environment)
        }
        #expect(environments.map(\.0) == [session, other])
        for (_, environment) in environments {
            #expect(environment.coverage == .none && environment.gate == "stopped")
            #expect(environment.environment == HydrangeaTraceEnvironmentRef(.container, id: "box"))
        }
    }

    @Test("a stop with no attributed exec records nothing, and the sequence restarts after one")
    func stopWithoutMembers() async throws {
        let port = FakeIngestPort()
        let sink = WorkspaceTraceSink(port: port)
        let engine = ObservingFakeEngine(nowMs: { 7 })
        await engine.setObservationSink(sink)
        _ = try await engine.ensureRunning(spec)
        await engine.stop(name: "box")
        _ = try await engine.ensureRunning(spec)
        _ = try await engine.exec("box", exec(["a"], for: session))
        await engine.stop(name: "box")
        _ = try await engine.ensureRunning(spec)
        _ = try await engine.exec("box", exec(["b"], for: session))
        await sink.quiesce()
        #expect(records(port.observations).map(\.record.seq) == [1, 1])
    }

    @Test("a VM engine names its guests as the shell feed does")
    func vmNaming() {
        var mapper = WorkspaceObservationMapper(environmentKind: .macVM, namePrefix: "mac-vm:")
        let exec = mapper.map(.execStarted(WorkspaceObservedExec(
            container: "vm1", generation: nil, execID: "e", sessionID: session, argv: ["ls"],
            pid: nil, atMs: 1)))
        #expect(records(exec).first?.container == "mac-vm:vm1")
        let stop = mapper.map(.containerStopped(container: "vm1", generation: nil, atMs: 2))
        guard case .environment(_, let environment, _) = try? #require(stop.first) else {
            Issue.record("expected an environment observation")
            return
        }
        #expect(environment.environment == HydrangeaTraceEnvironmentRef(.macVM, id: "mac-vm:vm1"))
    }

    // MARK: Writes and network

    @Test("a write and a connect the engine saw map to kernel write and connect records")
    func writesAndNetwork() async throws {
        let port = FakeIngestPort()
        let sink = WorkspaceTraceSink(port: port)
        let observer = WorkspaceEngineObserver(nowMs: { 11 })
        observer.setSink(sink)
        observer.report(.fileWrite(WorkspaceObservedWrite(
            container: "box", generation: 2, sessionID: session, path: "/wt/a.txt",
            operation: .create, pid: 55, command: "touch", atMs: 11)))
        observer.report(.networkConnect(WorkspaceObservedConnect(
            container: "box", generation: 2, sessionID: session, family: .tcp4,
            address: "93.184.216.34", port: 443, pid: 56, command: "curl", atMs: 12)))
        observer.report(.networkConnect(WorkspaceObservedConnect(
            container: "box", generation: 2, sessionID: session, family: .tcp6, address: "::1",
            port: 8080, atMs: 13)))
        observer.report(.networkConnect(WorkspaceObservedConnect(
            container: "box", generation: 2, sessionID: session, family: .unix,
            address: "/run/sock", atMs: 14)))
        await sink.quiesce()

        let seen = records(port.observations).map(\.record)
        #expect(seen.count == 4)
        #expect(seen[0].type == .known(.write) && seen[0].aux == 3 && seen[0].path == "/wt/a.txt")
        #expect(seen[0].comm == "touch" && seen[0].pid == 55)
        #expect(seen[1].type == .known(.connect) && seen[1].path == "tcp4 93.184.216.34:443")
        #expect(seen[1].aux == 443 && seen[1].comm == "curl")
        #expect(seen[2].path == "tcp6 [::1]:8080" && seen[3].path == "unix /run/sock")
        #expect(seen.map(\.seq) == [1, 2, 3, 4])
        #expect(WorkspaceObservedWrite.Operation.allCases.map(\.aux) == Array(1...8).map(UInt32.init))
    }

    // MARK: Loss and disabled

    @Test("an engine's own loss maps to a delivery loss for the named sessions")
    func engineLoss() {
        var mapper = WorkspaceObservationMapper()
        #expect(mapper.map(.loss(sessionIDs: [session], count: 4, atMs: 21)) == [
            .loss(sessionIDs: [session], source: .kernel, reason: .deliverySink, count: 4, atMs: 21),
        ])
    }

    @Test("a sink that cannot keep up drops, counts, and reports the loss before the next delivery")
    func shedIsReportedAsLoss() async throws {
        let port = FakeIngestPort()
        port.block()
        let sink = WorkspaceTraceSink(port: port, capacity: 1, nowMs: { 99 })
        let observer = WorkspaceEngineObserver(nowMs: { 1 })
        observer.setSink(sink)
        func write(_ path: String) {
            observer.report(.fileWrite(WorkspaceObservedWrite(
                container: "box", generation: 1, sessionID: session, path: path, operation: .create,
                atMs: 1)))
        }
        write("/1")
        for _ in 0..<2_000 where !port.hasEntered { try await Task.sleep(for: .milliseconds(1)) }
        #expect(port.hasEntered)
        // The drain holds /1; one fits behind it; the other two are shed.
        write("/2")
        write("/3")
        write("/4")
        #expect(sink.readout.shed == 2)
        port.release()
        await sink.quiesce()

        let kinds = port.observations.map { observation -> String in
            switch observation {
            case .kernel(_, _, let records, _): "kernel:" + (records.first?.path ?? "")
            case .loss(_, let source, let reason, let count, let atMs):
                "loss:\(source.rawValue):\(reason.rawValue):\(count):\(atMs)"
            default: "other"
            }
        }
        #expect(kinds == ["kernel:/1", "loss:kernel:deliverySink:2:99", "kernel:/2"])
        #expect(sink.readout.delivered == 2 && sink.readout.shed == 2)
        // A loss is reported once.
        write("/5")
        await sink.quiesce()
        #expect(port.observations.count == 4)
    }

    @Test("a trace that is off reports disabled and queues nothing; switching it on resumes")
    func disabledIsReported() async throws {
        let port = FakeIngestPort(enabled: false)
        let sink = WorkspaceTraceSink(port: port)
        let engine = ObservingFakeEngine(nowMs: { 5 })
        await engine.setObservationSink(sink)
        _ = try await engine.exec("box", exec(["ls"], for: session))
        await sink.quiesce()
        #expect(sink.status == .disabled && sink.readout.status == .disabled)
        #expect(sink.readout.ignoredWhileDisabled == 1 && sink.readout.delivered == 0)
        #expect(port.observations.isEmpty)

        port.setEnabled(true)
        _ = try await engine.exec("box", exec(["ls"], for: session))
        await sink.quiesce()
        #expect(sink.status == .active && sink.readout.delivered == 1)
        #expect(port.observations.count == 1)
    }

    @Test("a closed sink refuses what an engine still hands it, and removing the sink stops reports")
    func closedAndRemoved() async throws {
        let port = FakeIngestPort()
        let sink = WorkspaceTraceSink(port: port)
        let engine = ObservingFakeEngine(nowMs: { 5 })
        await engine.setObservationSink(sink)
        sink.close()
        _ = try await engine.exec("box", exec(["a"], for: session))
        #expect(sink.readout.rejectedAfterClose == 1 && sink.readout.delivered == 0)
        await engine.setObservationSink(nil)
        _ = try await engine.exec("box", exec(["b"], for: session))
        #expect(sink.readout.rejectedAfterClose == 1 && !engine.observer.hasSink)
        #expect(port.observations.isEmpty)
    }
}
