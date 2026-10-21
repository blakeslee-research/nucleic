#if os(Linux)
import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import HydrangeaWorkspacesLinux
import Testing

private final class RecordingObservationSink: WorkspaceObservationSink, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [HydrangeaTraceObservation] = []
    var observations: [HydrangeaTraceObservation] { lock.withLock { seen } }
    func observe(_ observation: HydrangeaTraceObservation) { lock.withLock { seen.append(observation) } }
}

/// C1 E1: the host-kernel engine reports attributed execs and stops through its observation sink.
@Suite("The host-kernel engine's trace observations")
struct HostKernelObservationTests {
    let a = SessionID(rawValue: "AAAAAAAA-1111-0000-0000-000000000001")

    private func attributedExec(_ f: EngineFixture, argv: [String]) -> WorkspaceExec {
        WorkspaceExec(argv: argv, workdir: f.worktree.path, attribution: .init(sessionID: a))
    }

    @Test func aGatedEnginesExecIsLeftToTheKernelAndItsStopEndsCoverage() async throws {
        let f = try EngineFixture()
        let sink = RecordingObservationSink()
        await f.engine.setObservationSink(sink)
        _ = try await f.engine.ensureRunning(f.spec())
        let handle = try await f.engine.exec("box1", attributedExec(f, argv: ["node", "agent.js"]))
        _ = await handle.wait()
        // The host kernel's gate reports this exec itself.
        #expect(sink.observations.isEmpty)

        await f.engine.stop(name: "box1")
        let stops = sink.observations.compactMap { observation -> (SessionID, HydrangeaTraceEnvironment)? in
            guard case .environment(let id, let environment, _) = observation else { return nil }
            return (id, environment)
        }
        #expect(stops.count == 1)
        #expect(stops.first?.0 == a && stops.first?.1.coverage == HydrangeaTraceCoverage.none)
        #expect(stops.first?.1.environment == HydrangeaTraceEnvironmentRef(.container, id: "box1"))
    }

    @Test func anUngatedEnginesAttributedExecIsReportedAndAMaintenanceExecIsNot() async throws {
        let f = try EngineFixture()
        let engine = HostKernelContainerEngine(
            configuration: .init(
                stateRoot: f.state.path, cgroups: f.cgroups,
                rootfs: HostKernelDirectoryRootfs(directories: ["agent:1": f.template.path]),
                runtime: f.runtime, defaultImage: "agent:1", stopGrace: .milliseconds(50)))
        let sink = RecordingObservationSink()
        await engine.setObservationSink(sink)
        _ = try await engine.ensureRunning(f.spec())
        let handle = try await engine.exec("box1", attributedExec(f, argv: ["/usr/bin/make", "all"]))
        _ = await handle.wait()
        _ = try await engine.exec("box1", .maintenance(argv: ["true"]))

        let kernel = sink.observations.compactMap { observation -> (String, String, HydrangeaTraceKernelRecord)? in
            guard case .kernel(let container, let generation, let records, _) = observation,
                let record = records.first
            else { return nil }
            return (container, generation, record)
        }
        #expect(kernel.count == 1)
        let one = try #require(kernel.first)
        #expect(one.0 == "box1" && one.1 == "engine:1")
        #expect(one.2.type == .known(.exec) && one.2.path == "/usr/bin/make" && one.2.comm == "make")
        #expect(one.2.sessions == [a] && one.2.seq == 1)

        // Removing the sink stops the reports.
        await engine.setObservationSink(nil)
        _ = try await engine.exec("box1", attributedExec(f, argv: ["ls"]))
        #expect(sink.observations.count == 1)
    }
}
#endif
