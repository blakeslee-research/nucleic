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

    @Test func theNodeIsTheIngestPortAndItsFlagIsTheTraceSetting() throws {
        let rig = try HydrangeaNodeTraceRig()
        let port: any WorkspaceTraceIngestPort = rig.trace(enabled: true)
        #expect(port.isTraceEnabled)
        let off: any WorkspaceTraceIngestPort = rig.trace(enabled: false)
        #expect(!off.isTraceEnabled)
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

    @Test func anEngineWriteAndConnectAreClassifiedLikeKernelRecords() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        await trace.process(HydrangeaNodeTraceResolverTests.openStep(Self.session, at: t0))
        let before = await trace.diagnostics.processedBatches

        let sink = WorkspaceTraceSink(port: trace)
        let observer = WorkspaceEngineObserver(nowMs: { t0 + 10 })
        observer.setSink(sink)
        observer.report(.fileWrite(WorkspaceObservedWrite(
            container: "ctr", generation: 1, sessionID: Self.session, path: "/wt/out.txt",
            operation: .create, command: "tee", atMs: t0 + 10)))
        observer.report(.networkConnect(WorkspaceObservedConnect(
            container: "ctr", generation: 1, sessionID: Self.session, family: .tcp4,
            address: "93.184.216.34", port: 443, command: "curl", atMs: t0 + 11)))
        await sink.quiesce()
        try await settle(trace, batches: before + 2)

        let events = try await HydrangeaNodeTraceTests.stored(trace)
        let write = try #require(events.compactMap { event -> HydrangeaTraceFileWrite? in
            guard case .fileWrite(let write) = event.body else { return nil }
            return write
        }.first)
        #expect(write.path == "/wt/out.txt" && write.op == .known(.create))
        #expect(write.scope == .known(.worktree))
        let connect = try #require(HydrangeaNodeTraceResolverTests.connects(events).first)
        #expect(connect.address == "93.184.216.34" && connect.port == 443)
        #expect(connect.family == .known(.tcp4))
    }

    @Test func aContainerStopEndsTheSessionsCoverageInTheTrace() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        await trace.process(HydrangeaNodeTraceResolverTests.openStep(Self.session, at: t0))
        let before = await trace.diagnostics.processedBatches

        let sink = WorkspaceTraceSink(port: trace)
        let observer = WorkspaceEngineObserver(nowMs: { t0 + 10 })
        observer.setSink(sink)
        observer.execStarted(
            container: "ctr", generation: 1, execID: "exec-1",
            exec: attributed(["sh"], for: Self.session), pid: 9, kernelReports: false)
        observer.containerStopped(container: "ctr", generation: 1)
        await sink.quiesce()
        try await settle(trace, batches: before + 2)

        let environments = try await HydrangeaNodeTraceTests.stored(trace).compactMap {
            event -> HydrangeaTraceEnvironment? in
            guard case .environment(let environment) = event.body else { return nil }
            return environment
        }
        let stopped = try #require(environments.last)
        #expect(stopped.coverage == .none && stopped.gate == "stopped")
        #expect(stopped.environment.id == "ctr")
    }

    @Test func aTraceThatIsOffReadsDisabledAndTheNodeProcessesNothing() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace(enabled: false)
        let sink = WorkspaceTraceSink(port: trace)
        let observer = WorkspaceEngineObserver(nowMs: { rig.nowMs })
        observer.setSink(sink)
        observer.execStarted(
            container: "ctr", generation: 1, execID: "exec-1",
            exec: attributed(["ls"], for: Self.session), pid: 4, kernelReports: false)
        await sink.quiesce()
        try await Task.sleep(for: .milliseconds(50))
        #expect(sink.status == .disabled)
        #expect(sink.readout.ignoredWhileDisabled == 1 && sink.readout.delivered == 0)
        #expect(await trace.diagnostics.processedBatches == 0)
    }
}
