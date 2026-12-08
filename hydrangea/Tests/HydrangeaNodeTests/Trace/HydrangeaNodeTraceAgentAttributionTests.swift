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
