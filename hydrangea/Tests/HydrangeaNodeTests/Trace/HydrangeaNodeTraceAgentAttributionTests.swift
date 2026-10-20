import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTrace
import Testing

@testable import HydrangeaNode

/// C3 A3: the first container process event is the session's agent, and credential reads are
/// evidence of the path alone.
@Suite("Trace agent attribution")
struct HydrangeaNodeTraceAgentAttributionTests {
    static let session = HydrangeaNodeTraceTests.session
    private static let agentPid: UInt32 = 311

    private static func record(
        _ seq: UInt64, _ type: HydrangeaTraceKernelRecord.RecordType, pid: UInt32, comm: String,
        path: String, cgroup: UInt64 = 70
    ) -> HydrangeaTraceKernelRecord {
        HydrangeaTraceKernelRecord(
            seq: seq, subjectID: 7, cgroupID: cgroup, dropped: 0, pid: pid, type: .known(type),
            action: "observed", aux: 0, comm: comm, path: path, sessions: [session])
    }

    private static func environment(agentPid: UInt32?) -> HydrangeaTraceEnvironment {
        HydrangeaTraceEnvironment(
            environment: .init(.container, id: "ctr"), coverage: .containerWithShell,
            gate: "gate: observe", agentPid: agentPid)
    }

    @Test func theFirstExecOfTheAgentPidAndItsLaterWritesAndReadsCarryAgentRuntime() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        await trace.process([
            .environment(
                sessionID: Self.session, environment: Self.environment(agentPid: Self.agentPid),
                atMs: t0),
            .kernel(container: "ctr", generation: "g", records: [
                Self.record(1, .exec, pid: Self.agentPid, comm: "claude", path: "/usr/bin/claude"),
                Self.record(2, .write, pid: Self.agentPid, comm: "claude", path: "/home/agent/log"),
                Self.record(3, .read, pid: Self.agentPid, comm: "claude",
                            path: "/home/agent/.credentials.json"),
                // A tool the agent started is a different process, so it is not the runtime.
                Self.record(4, .exec, pid: 912, comm: "cat", path: "/bin/cat"),
                Self.record(5, .read, pid: 912, comm: "cat", path: "/home/agent/.netrc"),
            ], atMs: t0 + 1),
        ])
        _ = try await trace.quiesce(sessionID: Self.session)
        let events = try await HydrangeaNodeTraceTests.stored(trace)
            .filter { [.processExec, .fileWrite, .credentialRead].contains($0.body.kind) }
        #expect(events.map(\.attribution.process?.pid) == [311, 311, 311, 912, 912])
        #expect(events.map(\.attribution.process?.role) == [
            .known(.agentRuntime), .known(.agentRuntime), .known(.agentRuntime),
            .known(.unknown), .known(.unknown),
        ])
    }

    @Test func withoutAnAgentPidNothingIsMarkedAsTheRuntime() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        await trace.process([
            .environment(
                sessionID: Self.session, environment: Self.environment(agentPid: nil), atMs: t0),
            .kernel(container: "ctr", generation: "g", records: [
                Self.record(1, .exec, pid: Self.agentPid, comm: "claude", path: "/usr/bin/claude"),
            ], atMs: t0 + 1),
        ])
        _ = try await trace.quiesce(sessionID: Self.session)
        let exec = try #require(try await HydrangeaNodeTraceTests.stored(trace)
            .first { $0.body.kind == .processExec })
        #expect(exec.attribution.process?.role == .known(.unknown))
    }

    @Test func aCredentialReadIsReportedByPathAndNoValueReachesAnyEvent() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        // The canary stands for the file's contents: the gate record carries a path, never data.
        let canary = "sk-ant-oat01-CANARY-\(UUID().uuidString)"
        let home = rig.root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let secret = home.appendingPathComponent(".credentials.json")
        try canary.write(to: secret, atomically: true, encoding: .utf8)
        _ = try Data(contentsOf: secret)
        await trace.process([
            .environment(
                sessionID: Self.session, environment: Self.environment(agentPid: Self.agentPid),
                atMs: t0),
            .kernel(container: "ctr", generation: "g", records: [
                Self.record(1, .read, pid: 912, comm: "cat", path: secret.path),
                Self.record(2, .read, pid: Self.agentPid, comm: "claude", path: secret.path),
            ], atMs: t0 + 1),
        ])
        _ = try await trace.quiesce(sessionID: Self.session)
        let events = try await HydrangeaNodeTraceTests.stored(trace)
        let reads = events.filter { $0.body.kind == .credentialRead }
        #expect(reads.count == 2)
        for read in reads {
            guard case .credentialRead(let body) = read.body else { continue }
            #expect(body.path == secret.path && body.via == .known(.kernel))
        }
        let encoded = String(decoding: try JSONEncoder().encode(events), as: UTF8.self)
        #expect(!encoded.contains(canary))
    }
}
