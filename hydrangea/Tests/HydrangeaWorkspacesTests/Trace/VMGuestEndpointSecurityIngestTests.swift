import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// Records every observation, in order.
private final class RecordingObservationSink: WorkspaceObservationSink, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [HydrangeaTraceObservation] = []

    func observe(_ observation: HydrangeaTraceObservation) {
        lock.withLock { items.append(observation) }
    }

    var observations: [HydrangeaTraceObservation] { lock.withLock { items } }

    var environments: [(SessionID, HydrangeaTraceEnvironment)] {
        observations.compactMap {
            guard case .environment(let session, let environment, _) = $0 else { return nil }
            return (session, environment)
        }
    }

    /// The pump's ES `kernel` observations: generation and records.
    var esKernels: [(generation: String, records: [HydrangeaTraceKernelRecord])] {
        observations.compactMap {
            guard case .kernel(_, let generation, let records, _) = $0,
                generation.hasPrefix(VMGuestEndpointSecurityMapper.generationPrefix)
            else { return nil }
            return (generation, records)
        }
    }

    var losses: [(sessions: [SessionID], reason: HydrangeaTraceGap.Reason)] {
        observations.compactMap {
            guard case .loss(let sessions, _, let reason, _, _) = $0 else { return nil }
            return (sessions, reason)
        }
    }
}

/// C4 Brief C: the host-side ingest of a macOS guest's Endpoint Security feed
/// (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §6), over the scripted fake guest agent.
@Suite("VM guest Endpoint Security ingest", .serialized)
struct VMGuestEndpointSecurityIngestTests {
    static let vm = "dev-mac"
    static let environmentID = "mac-vm:dev-mac"
    static let session = SessionID(rawValue: "es-session-a")
    static let other = SessionID(rawValue: "es-session-b")
    static let roots: VMGuestEndpointSecurityPump.Roots = { session, _ in
        [.init(path: "/work/\(session.rawValue)", scope: .known(.worktree))]
    }

    /// A pump whose polls come quickly, behind the macOS VM engine's own observer.
    private func rig(
        source: FakeVMGuestEndpointSecuritySource?, leaseTap: LeaseGuestTraceTap? = nil
    ) -> (RecordingObservationSink, VMGuestEndpointSecurityPump, WorkspaceEngineObserver) {
        let sink = RecordingObservationSink()
        let pump = VMGuestEndpointSecurityPump(
            downstream: sink, source: source, capability: FakeVMGuestEndpointSecuritySource.capability,
            roots: Self.roots, pollInterval: .milliseconds(2), nowMs: { 1_790_000_000_000 },
            leaseTap: leaseTap)
        let observer = WorkspaceEngineObserver(
            environmentKind: .macVM, namePrefix: VMGuestEndpointSecurityMapper.environmentPrefix,
            nowMs: { 1_790_000_000_000 })
        observer.setSink(pump)
        return (sink, pump, observer)
    }

    private func exec(
        _ observer: WorkspaceEngineObserver, _ session: SessionID = session, argv: [String] = ["/usr/bin/make"]
    ) {
        observer.execStarted(
            container: Self.vm, generation: nil, execID: "exec-\(session.rawValue)",
            exec: WorkspaceExec(
                argv: argv, workdir: "/work", attribution: WorkspaceExecAttribution(sessionID: session)),
            pid: 77, kernelReports: false)
    }

    private func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<2_000 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return await condition()
    }

    private func activeSource() -> FakeVMGuestEndpointSecuritySource {
        FakeVMGuestEndpointSecuritySource(
            vm: Self.vm, status: FakeVMGuestEndpointSecuritySource.status(.active))
    }

    // MARK: 1. No source

    // MARK: 2. Active

    @Test func anActiveGuestsRecordsArriveUnderItsBootFiledToTheMember() async throws {
        let source = activeSource()
        await source.exec(vm: Self.vm, path: "/usr/bin/clang", pid: 410)
        await source.write(vm: Self.vm, path: "/work/es-session-a/a.o", op: .create)
        let (sink, pump, observer) = rig(source: source)
        exec(observer)

        #expect(await eventually { sink.esKernels.flatMap(\.records).count == 2 })
        let environment = try #require(sink.environments.first?.1)
        #expect(sink.environments.count == 1)
        #expect(environment.coverage == .macGuestEndpointSecurity)
        #expect(environment.coverage.level == .partial && !environment.coverage.has(.network))
        #expect(environment.gate == "es:active")

        let kernel = try #require(sink.esKernels.first)
        #expect(kernel.generation == "es:boot-a")
        let records = sink.esKernels.flatMap(\.records)
        #expect(records.map(\.seq) == [1, 2])
        #expect(records.map { $0.type.known } == [.exec, .write])
        #expect(records[0].path == "/usr/bin/clang" && records[0].comm == "clang" && records[0].pid == 410)
        #expect(records[1].aux == WorkspaceObservedWrite.Operation.create.aux)
        #expect(records.allSatisfy {
            $0.sessions == [Self.session] && $0.subjectID == 0 && $0.cgroupID == nil
                && $0.action == "observed"
        })
        guard case .kernel(let container, _, _, _) = try #require(sink.observations.first {
            if case .kernel(_, let generation, _, _) = $0 { generation.hasPrefix("es:") } else { false }
        }) else { return }
        #expect(container == Self.environmentID)
        #expect(pump.isPolling(vm: Self.vm))

        // The resume point follows the highest sequence: the next poll asks past it.
        #expect(await eventually {
            await source.requests(vm: Self.vm).contains { $0.afterSeq == 2 }
        })
        #expect(await source.requests(vm: Self.vm).first?.afterSeq == 0)
        #expect(await source.requests(vm: Self.vm).first?.maxBytes == VMGuestEndpointSecurityPump.defaultMaxBytes)
        pump.close()
    }

    // MARK: 4. Losing ES

    @Test func aMidSessionLossOfThePrivacyGrantIsAGapAndShellOnly() async throws {
        let source = activeSource()
        await source.exec(vm: Self.vm, path: "/usr/bin/true")
        let (sink, pump, observer) = rig(source: source)
        exec(observer)
        #expect(await eventually { !sink.esKernels.isEmpty })

        await source.setStatus(vm: Self.vm, FakeVMGuestEndpointSecuritySource.status(.notPermitted))
        #expect(await eventually { !sink.losses.isEmpty })
        #expect(await eventually { !pump.isPolling(vm: Self.vm) })

        let losses = sink.losses
        #expect(losses.count == 1)
        #expect(losses.first?.sessions == [Self.session] && losses.first?.reason == .kernelRing)
        let gates = sink.environments.map(\.1.gate)
        #expect(gates == ["es:active", "es:notPermitted"])
        let last = try #require(sink.environments.last?.1)
        #expect(last.coverage == .shellOnly)
        // The gap goes ahead of the shell-only environment.
        let lossIndex = try #require(sink.observations.firstIndex {
            if case .loss = $0 { true } else { false }
        })
        let shellOnlyIndex = try #require(sink.observations.lastIndex {
            if case .environment = $0 { true } else { false }
        })
        #expect(lossIndex < shellOnlyIndex)
        let polls = await source.drainCount
        try await Task.sleep(for: .milliseconds(30))
        #expect(await source.drainCount == polls)
    }

    // MARK: 5. A new boot

    // MARK: 6. Two members

    // MARK: 7. Stop

    // MARK: 8. Pass-through

    // MARK: Leases
}
