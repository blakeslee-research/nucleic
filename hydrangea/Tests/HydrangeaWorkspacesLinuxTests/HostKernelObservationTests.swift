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
}
#endif
