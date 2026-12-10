import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTrace
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

/// C4 Brief C over a real node trace: a macOS guest's Endpoint Security records, as the mapper
/// produces them from wire-decoded drains (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §6). The node's
/// de-duplication, `dropped` gaps and shared-subject marks are exercised for a container id that is
/// no gate's (`mac-vm:<name>`, generation `es:<bootID>`), and the step summary is read as B7 reads it.
@Suite("Hydrangea node trace Endpoint Security", .serialized)
struct HydrangeaNodeTraceEndpointSecurityTests {
    static let session = HydrangeaNodeTraceTests.session
    static let other = HydrangeaNodeTraceTests.other
    static let vm = "dev-mac"
    static let environmentID = "mac-vm:dev-mac"
    static let extensionID = "com.example.guest.es"
    static let capability = VMGuestEndpointSecurityCapability(expectedExtensionID: extensionID)
    static let worktree: [HydrangeaTraceEnvironment.Root] = [.init(path: "/wt", scope: .known(.worktree))]

    static func status(_ state: VMGuestEndpointSecurityState) -> VMGuestEndpointSecurityStatus {
        VMGuestEndpointSecurityStatus(
            state: .known(state), extensionID: extensionID, agentWireVersion: 4)
    }

    /// A drain as the guest agent sends it: wire JSON, decoded.
    static func drain(
        _ records: [VMGuestEndpointSecurityRecord], boot: String = "boot-a",
        status: VMGuestEndpointSecurityStatus = status(.active)
    ) -> VMGuestEndpointSecurityDrain {
        VMGuestEndpointSecurityWire.decode(
            reply: VMGuestEndpointSecurityWire.reply(
                status: status, bootID: boot, eventLines: records.map(\.line)),
            agentWireVersion: status.agentWireVersion)
    }

    static func exec(_ seq: UInt64, _ path: String, dropped: UInt64 = 0) -> VMGuestEndpointSecurityRecord {
        VMGuestEndpointSecurityRecord(
            seq: seq, type: .exec, pid: 600 + Int32(seq), ppid: 1,
            comm: String(path.split(separator: "/").last ?? ""), path: path, dropped: dropped)
    }

    static func write(
        _ seq: UInt64, _ path: String, op: WorkspaceObservedWrite.Operation = .create,
        dropped: UInt64 = 0
    ) -> VMGuestEndpointSecurityRecord {
        VMGuestEndpointSecurityRecord(
            seq: seq, type: .write, pid: 700, ppid: 1, comm: "cc", path: path, op: op,
            dropped: dropped)
    }

    /// The engine's own exec record for the VM, as its observer maps it.
    static func engineExec(_ session: SessionID, seq: UInt64, atMs: UInt64) -> HydrangeaTraceObservation {
        .kernel(
            container: environmentID, generation: "engine:0",
            records: [HydrangeaTraceKernelRecord(
                seq: seq, subjectID: 0, cgroupID: nil, dropped: 0, pid: 77, type: .known(.exec),
                action: "observed", aux: 0, comm: "make", path: "/usr/bin/make", sessions: [session])],
            atMs: atMs)
    }

    static func started(_ index: Int) -> HydrangeaTraceAgentSignal {
        HydrangeaNodeTraceQueryTests.started(index)
    }

    static func completed(_ index: Int) -> HydrangeaTraceAgentSignal {
        HydrangeaNodeTraceQueryTests.completed(index)
    }

    static func gaps(_ events: [HydrangeaTraceEvent]) -> [HydrangeaTraceGap] {
        events.compactMap { event -> HydrangeaTraceGap? in
            guard case .gap(let gap) = event.body else { return nil }
            return gap
        }
    }

    static func reasons(_ evidence: HydrangeaTraceEvidence) -> [HydrangeaTraceUnknownReason] {
        if case .unknown(let reasons) = evidence { return reasons }
        return []
    }

    // MARK: De-dup and the step summary

    @Test func redeliveredOverlapIsDroppedAndAnESStepWithoutWritesProvesNone() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        var mapper = VMGuestEndpointSecurityMapper(vm: Self.vm, capability: Self.capability)
        var batch: [HydrangeaTraceObservation] = [
            .agent(sessionID: Self.session, signal: .runStarted, atMs: t0),
        ]
        batch += mapper.addMember(Self.session, roots: Self.worktree, atMs: t0)
        batch += mapper.apply(status: Self.status(.active), atMs: t0 + 1)
        // Each step's call is announced first, as every real adapter does, at the VM the agent runs in.
        batch.append(.agent(
            sessionID: Self.session, signal: .toolCallStarted(toolCallID: "c0", toolName: "Bash"),
            atMs: t0 + 9, environment: mapper.environmentRef))
        batch.append(.agent(sessionID: Self.session, signal: Self.started(0), atMs: t0 + 10))
        batch.append(Self.engineExec(Self.session, seq: 1, atMs: t0 + 11))
        batch += mapper.ingest(
            Self.drain([Self.exec(1, "/usr/bin/make"), Self.write(2, "/wt/a.o")]), atMs: t0 + 12)
        batch.append(.agent(sessionID: Self.session, signal: Self.completed(0), atMs: t0 + 20))
        batch.append(.agent(
            sessionID: Self.session, signal: .toolCallStarted(toolCallID: "c1", toolName: "Bash"),
            atMs: t0 + 4_999, environment: mapper.environmentRef))
        batch.append(.agent(sessionID: Self.session, signal: Self.started(1), atMs: t0 + 5_000))
        // The next poll overlaps the last: the guest resends 1 and 2 ahead of 3 (at-least-once).
        batch += mapper.ingest(
            Self.drain([Self.exec(1, "/usr/bin/make"), Self.write(2, "/wt/a.o"), Self.exec(3, "/usr/bin/true")]),
            atMs: t0 + 5_001)
        batch.append(.agent(sessionID: Self.session, signal: Self.completed(1), atMs: t0 + 5_010))
        batch.append(.agent(
            sessionID: Self.session, signal: .toolCallStarted(toolCallID: "c2", toolName: "Bash"),
            atMs: t0 + 9_999, environment: mapper.environmentRef))
        batch.append(.agent(sessionID: Self.session, signal: Self.started(2), atMs: t0 + 10_000))
        batch.append(.agent(sessionID: Self.session, signal: .turnCompleted, atMs: t0 + 10_001))
        await trace.process(batch)
        rig.advance(20_000)

        #expect(await trace.diagnostics.duplicateKernelRecords == 2)
        let events = try await HydrangeaNodeTraceTests.stored(trace)
        let esExecs = events.filter {
            $0.body.type == "processExec" && $0.attribution.sourceGeneration == "es:boot-a"
        }
        #expect(esExecs.map(\.attribution.sourceSeq) == [1, 3])
        #expect(esExecs.allSatisfy {
            $0.attribution.environment.id == Self.environmentID
                && $0.attribution.coverage == .macGuestEndpointSecurity
                && $0.attribution.subject?.precision == .exact
        })
        // The engine's copy of the requested exec is its own evidence (Brief F holds it back later).
        #expect(events.filter { $0.attribution.sourceGeneration == "engine:0" }.count == 1)
        let writes = events.filter { $0.body.type == "fileWrite" }
        #expect(writes.count == 1)
        guard case .fileWrite(let write) = writes.first?.body else { return }
        #expect(write.scope == .worktree && write.op == .create)

        // Step 1 ran only an exec: ES vouches for the writes, never for the network.
        let summary = try await trace.stepSummary(sessionID: Self.session, turn: 0, step: 1)
        #expect(summary.coverage == .macGuestEndpointSecurity)
        #expect(summary.outsideWorktreeWrite == .notObserved)
        #expect(summary.gitDirWrite == .notObserved)
        #expect(Self.reasons(summary.networkReach) == [.facetMissing(environment: Self.environmentID)])
        #expect(Self.reasons(summary.credentialRead) == [.facetMissing(environment: Self.environmentID)])
    }

    // MARK: Gaps for a container id that is no gate's (risk 3)

}
