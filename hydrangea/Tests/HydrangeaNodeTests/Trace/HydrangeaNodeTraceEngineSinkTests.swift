import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

/// C1 E1: the engines' sink over a real node trace (hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §6).
@Suite("Hydrangea node trace engine sink", .serialized)
struct HydrangeaNodeTraceEngineSinkTests {
    static let session = HydrangeaNodeTraceTests.session
    static let other = HydrangeaNodeTraceTests.other

    private func attributed(_ argv: [String], for session: SessionID) -> WorkspaceExec {
        WorkspaceExec(
            argv: argv, workdir: "/wt", attribution: WorkspaceExecAttribution(sessionID: session))
    }

    private func settle(_ trace: HydrangeaNodeTrace, batches: Int) async throws {
        for _ in 0..<500 where await trace.diagnostics.processedBatches < batches {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func anEngineExecIsRecordedUnderItsSessionAndStep() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        // The session has a tool call open, so an event placed now charges its step.
        await trace.process(HydrangeaNodeTraceResolverTests.openStep(Self.session, at: t0))
        let before = await trace.diagnostics.processedBatches

        let sink = WorkspaceTraceSink(port: trace)
        let observer = WorkspaceEngineObserver(nowMs: { t0 + 10 })
        observer.setSink(sink)
        observer.execStarted(
            container: "ctr", generation: 2, execID: "exec-1",
            exec: attributed(["/usr/bin/make", "all"], for: Self.session), pid: 321,
            kernelReports: false)
        await sink.quiesce()
        try await settle(trace, batches: before + 1)

        let events = try await HydrangeaNodeTraceTests.stored(trace)
        let exec = try #require(events.first { $0.body.type == "processExec" })
        guard case .processExec(let body) = exec.body else { return }
        #expect(body.path == "/usr/bin/make" && body.comm == "make" && body.pid == 321)
        #expect(exec.sessionID == Self.session)
        #expect(exec.attribution.step.index == 0)
        #expect(exec.attribution.environment == HydrangeaTraceEnvironmentRef(.container, id: "ctr"))
        #expect(exec.attribution.sourceGeneration == "engine:2")
    }

}
