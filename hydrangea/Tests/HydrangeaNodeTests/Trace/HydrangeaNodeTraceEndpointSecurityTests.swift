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
        batch.append(.agent(sessionID: Self.session, signal: Self.started(0), atMs: t0 + 10))
        batch.append(Self.engineExec(Self.session, seq: 1, atMs: t0 + 11))
        batch += mapper.ingest(
            Self.drain([Self.exec(1, "/usr/bin/make"), Self.write(2, "/wt/a.o")]), atMs: t0 + 12)
        batch.append(.agent(sessionID: Self.session, signal: Self.completed(0), atMs: t0 + 20))
        batch.append(.agent(sessionID: Self.session, signal: Self.started(1), atMs: t0 + 5_000))
        // The next poll overlaps the last: the guest resends 1 and 2 ahead of 3 (at-least-once).
        batch += mapper.ingest(
            Self.drain([Self.exec(1, "/usr/bin/make"), Self.write(2, "/wt/a.o"), Self.exec(3, "/usr/bin/true")]),
            atMs: t0 + 5_001)
        batch.append(.agent(sessionID: Self.session, signal: Self.completed(1), atMs: t0 + 5_010))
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

    @Test func aShellOnlyStepIsNeverNotObservedAndLosingESIsAGap() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        var shellOnly = VMGuestEndpointSecurityMapper(vm: Self.vm, capability: Self.capability)
        var batch: [HydrangeaTraceObservation] = [
            .agent(sessionID: Self.session, signal: .runStarted, atMs: t0),
        ]
        batch += shellOnly.addMember(Self.session, roots: Self.worktree, atMs: t0)
        // No source: shell only, es:absent.
        batch += shellOnly.apply(status: nil, atMs: t0 + 1)
        batch.append(.agent(sessionID: Self.session, signal: Self.started(0), atMs: t0 + 10))
        batch.append(Self.engineExec(Self.session, seq: 1, atMs: t0 + 11))
        batch.append(.agent(sessionID: Self.session, signal: Self.completed(0), atMs: t0 + 20))
        batch.append(.agent(sessionID: Self.session, signal: .turnCompleted, atMs: t0 + 21))
        await trace.process(batch)
        rig.advance(10_000)

        let shell = try await trace.stepSummary(sessionID: Self.session, turn: 0, step: 0)
        #expect(shell.coverage == .shellOnly)
        #expect(shell.outsideWorktreeWrite != .notObserved)
        #expect(Self.reasons(shell.outsideWorktreeWrite).contains(.facetMissing(environment: Self.environmentID)))
        #expect(Self.reasons(shell.networkReach).contains(.facetMissing(environment: Self.environmentID)))

        // A second turn: ES is on for step 0, and the privacy grant is lost during step 1.
        let t1 = rig.nowMs
        var es = VMGuestEndpointSecurityMapper(vm: Self.vm, capability: Self.capability)
        batch = [.agent(sessionID: Self.session, signal: .runStarted, atMs: t1)]
        batch += es.addMember(Self.session, roots: Self.worktree, atMs: t1)
        batch += es.apply(status: Self.status(.active), atMs: t1 + 1)
        batch.append(.agent(sessionID: Self.session, signal: Self.started(0), atMs: t1 + 10))
        batch += es.ingest(Self.drain([Self.exec(1, "/usr/bin/true")]), atMs: t1 + 11)
        batch.append(.agent(sessionID: Self.session, signal: Self.completed(0), atMs: t1 + 20))
        batch.append(.agent(sessionID: Self.session, signal: Self.started(1), atMs: t1 + 5_000))
        let lost = es.ingest(Self.drain([], status: Self.status(.notPermitted)), atMs: t1 + 5_001)
        batch += lost
        batch.append(.agent(sessionID: Self.session, signal: Self.completed(1), atMs: t1 + 5_010))
        batch.append(.agent(sessionID: Self.session, signal: .turnCompleted, atMs: t1 + 5_011))
        await trace.process(batch)
        rig.advance(10_000)

        guard case .loss(_, .kernel, .kernelRing, _, _) = try #require(lost.first) else {
            Issue.record("losing ES leads with a kernel ring loss, got \(lost)")
            return
        }
        let clean = try await trace.stepSummary(sessionID: Self.session, turn: 1, step: 0)
        #expect(clean.outsideWorktreeWrite == .notObserved)
        let degraded = try await trace.stepSummary(sessionID: Self.session, turn: 1, step: 1)
        let reasons = Self.reasons(degraded.outsideWorktreeWrite)
        #expect(reasons.contains(.gap))
        #expect(reasons.contains(.facetMissing(environment: Self.environmentID)))
        let gates = try await HydrangeaNodeTraceTests.stored(trace).compactMap { event -> String? in
            guard case .environment(let environment) = event.body else { return nil }
            return environment.gate
        }
        #expect(gates == ["es:absent", "es:active", "es:notPermitted"])
    }

    // MARK: Gaps for a container id that is no gate's (risk 3)

    @Test func aDroppedJumpIsARingGapInEveryMemberPerBoot() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        rig.own(Self.other)
        let trace = rig.trace()
        let t0 = rig.nowMs
        var mapper = VMGuestEndpointSecurityMapper(vm: Self.vm, capability: Self.capability)
        var batch: [HydrangeaTraceObservation] = []
        batch += mapper.addMember(Self.session, roots: Self.worktree, atMs: t0)
        batch += mapper.addMember(Self.other, roots: Self.worktree, atMs: t0)
        batch += mapper.apply(status: Self.status(.active), atMs: t0 + 1)
        // The engine's own records under the same id keep their own `dropped` namespace.
        batch.append(Self.engineExec(Self.session, seq: 1, atMs: t0 + 2))
        batch += mapper.ingest(
            Self.drain([Self.exec(1, "/usr/bin/make"), Self.write(7, "/wt/b.o", dropped: 5)]),
            atMs: t0 + 3)
        // A new boot restarts both the sequence and the cumulative counter.
        batch += mapper.ingest(Self.drain([Self.exec(1, "/usr/bin/make")], boot: "boot-b"), atMs: t0 + 4)
        batch += mapper.ingest(
            Self.drain([Self.write(2, "/wt/c.o", dropped: 2)], boot: "boot-b"), atMs: t0 + 5)
        await trace.process(batch)

        for member in [Self.session, Self.other] {
            _ = try await trace.quiesce(sessionID: member)
            let gaps = Self.gaps(try await HydrangeaNodeTraceTests.stored(trace, member))
                .filter { $0.reason == .kernelRing }
            #expect(gaps.map(\.count) == [5, 2])
        }
        // The new boot's seq 1 is not taken for boot-a's.
        #expect(await trace.diagnostics.duplicateKernelRecords == 0)
        let filed = try await HydrangeaNodeTraceTests.stored(trace, Self.session)
            .filter { $0.attribution.sourceGeneration?.hasPrefix("es:") == true }
        #expect(filed.map { $0.attribution.sourceGeneration ?? "" } == [
            "es:boot-a", "es:boot-a", "es:boot-b", "es:boot-b",
        ])
        // Two members: every record names both, so the subject is a lock identity.
        #expect(filed.allSatisfy { $0.attribution.subject?.precision == .lockIdentity })
    }

    @Test func aSharedVMMarksTheOtherMembersOpenStep() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        rig.own(Self.other)
        let trace = rig.trace()
        let t0 = rig.nowMs
        var mapper = VMGuestEndpointSecurityMapper(vm: Self.vm, capability: Self.capability)
        var batch = HydrangeaNodeTraceResolverTests.openStep(Self.other, at: t0)
        batch += mapper.addMember(Self.session, roots: Self.worktree, atMs: t0)
        batch += mapper.addMember(Self.other, roots: Self.worktree, atMs: t0)
        batch += mapper.apply(status: Self.status(.active), atMs: t0 + 2)
        batch += mapper.ingest(Self.drain([Self.write(1, "/wt/a")]), atMs: t0 + 3)
        await trace.process(batch)
        _ = try await trace.quiesce(sessionID: Self.session)
        _ = try await trace.quiesce(sessionID: Self.other)

        let write = try #require(try await HydrangeaNodeTraceTests.stored(trace).first {
            $0.body.kind == .fileWrite
        })
        #expect(write.attribution.subject?.precision == .lockIdentity)
        let gap = try #require(try await HydrangeaNodeTraceTests.stored(trace, Self.other).first {
            $0.body.kind == .gap
        })
        guard case .gap(let body) = gap.body else { return }
        #expect(body.reason == .sharedSubject && gap.attribution.step.index == 0)
    }
}
