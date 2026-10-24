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

    @Test func withNoSourceTheFirstExecDeclaresShellOnlyAbsentAndNeverPolls() async throws {
        let (sink, pump, observer) = rig(source: nil)
        exec(observer)
        exec(observer, argv: ["/usr/bin/git", "status"])

        let environments = sink.environments
        #expect(environments.count == 1)
        let (session, environment) = try #require(environments.first)
        #expect(session == Self.session)
        #expect(environment.environment == HydrangeaTraceEnvironmentRef(.macVM, id: Self.environmentID))
        #expect(environment.coverage == .shellOnly && environment.coverage.level == .shellOnly)
        #expect(environment.gate == "es:absent")
        #expect(environment.roots == [.init(path: "/work/es-session-a", scope: .known(.worktree))])
        // The environment goes ahead of the exec that announced it; both execs pass through.
        guard case .environment = sink.observations.first else {
            Issue.record("the environment leads, got \(sink.observations)")
            return
        }
        #expect(sink.observations.filter { if case .kernel = $0 { true } else { false } }.count == 2)
        #expect(!pump.isPolling(vm: Self.vm))
        #expect(pump.vmNames == [Self.vm])
    }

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

    @Test func aRenameIsTwoRecordsAndAnUnknownKindIsSkippedPastNotRedelivered() async throws {
        let source = activeSource()
        await source.rename(vm: Self.vm, from: "/work/es-session-a/draft", to: "/tmp/final")
        await source.unknownKind(vm: Self.vm)
        let (sink, pump, observer) = rig(source: source)
        exec(observer)

        #expect(await eventually { !sink.esKernels.isEmpty })
        let records = sink.esKernels.flatMap(\.records)
        #expect(records.map(\.path) == ["/work/es-session-a/draft", "/tmp/final"])
        #expect(records.map(\.aux) == [
            WorkspaceObservedWrite.Operation.rename.aux, WorkspaceObservedWrite.Operation.create.aux,
        ])
        #expect(records.allSatisfy { $0.seq == 1 })
        // The skipped line's sequence is taken, so it is never asked for again.
        #expect(await eventually {
            await source.requests(vm: Self.vm).contains { $0.afterSeq == 2 }
        })
        #expect(pump.mapper(vm: Self.vm)?.counters.skipped == 1)
        pump.close()
    }

    @Test func maxBytesPagesTheBacklogWithoutWaitingForThePollInterval() async throws {
        let source = activeSource()
        for index in 0..<6 { await source.write(vm: Self.vm, path: "/work/f\(index)") }
        let sink = RecordingObservationSink()
        // A poll interval long enough that only the truncated-reply path can finish the backlog.
        let pump = VMGuestEndpointSecurityPump(
            downstream: sink, source: source, capability: FakeVMGuestEndpointSecuritySource.capability,
            roots: Self.roots, pollInterval: .seconds(3_600), maxBytes: 200)
        pump.observe(.kernel(
            container: Self.environmentID, generation: "engine:0",
            records: [Self.engineRecord(session: Self.session)], atMs: 1))

        #expect(await eventually { sink.esKernels.flatMap(\.records).count == 6 })
        #expect(sink.esKernels.count > 1)
        #expect(sink.esKernels.flatMap(\.records).map(\.seq) == [1, 2, 3, 4, 5, 6])
        pump.close()
    }

    static func engineRecord(session: SessionID, seq: UInt64 = 1) -> HydrangeaTraceKernelRecord {
        HydrangeaTraceKernelRecord(
            seq: seq, subjectID: 0, cgroupID: nil, dropped: 0, pid: 77, type: .known(.exec),
            action: "observed", aux: 0, comm: "make", path: "/usr/bin/make", sessions: [session])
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

    @Test func aFailedDrainTurnsTheFacetsOffWithAGap() async throws {
        let source = activeSource()
        let (sink, pump, observer) = rig(source: source)
        await source.failNextDrain(vm: Self.vm)
        exec(observer)

        #expect(await eventually { !sink.losses.isEmpty })
        #expect(await eventually { !pump.isPolling(vm: Self.vm) })
        #expect(sink.environments.map(\.1.gate) == ["es:active", "es:failed"])
        #expect(sink.environments.last?.1.coverage == .shellOnly)
        #expect(pump.mapper(vm: Self.vm)?.drainFailed == true)
        // A member that joins later is told the current verdict.
        exec(observer, Self.other)
        #expect(sink.environments.last?.0 == Self.other)
        #expect(sink.environments.last?.1.gate == "es:failed")
    }

    @Test func aMismatchedExtensionAndAnOldAgentNeverPoll() async throws {
        for status in [
            FakeVMGuestEndpointSecuritySource.status(.active, extensionID: "com.example.other"),
            FakeVMGuestEndpointSecuritySource.status(.active, version: 3),
        ] {
            let source = FakeVMGuestEndpointSecuritySource(vm: Self.vm, status: status)
            let (sink, pump, observer) = rig(source: source)
            exec(observer)
            #expect(await eventually { !sink.environments.isEmpty })
            #expect(await eventually { !pump.isPolling(vm: Self.vm) })
            #expect(sink.environments.first?.1.coverage == .shellOnly)
            #expect(await source.drainCount == 0)
            #expect(sink.losses.isEmpty)
        }
    }

    // MARK: 5. A new boot

    @Test func aNewBootRestartsSequencing() async throws {
        let source = activeSource()
        for _ in 0..<3 { await source.exec(vm: Self.vm, path: "/usr/bin/true") }
        let (sink, pump, observer) = rig(source: source)
        exec(observer)
        #expect(await eventually { sink.esKernels.flatMap(\.records).count == 3 })
        #expect(await eventually { await source.requests(vm: Self.vm).contains { $0.afterSeq == 3 } })

        await source.boot(vm: Self.vm, id: "boot-b")
        await source.exec(vm: Self.vm, path: "/usr/bin/env")
        await source.write(vm: Self.vm, path: "/work/es-session-a/x")
        #expect(await eventually { sink.esKernels.contains { $0.generation == "es:boot-b" } })

        let boot = sink.esKernels.filter { $0.generation == "es:boot-b" }.flatMap(\.records)
        #expect(boot.map(\.seq) == [1, 2])
        #expect(boot.map(\.path) == ["/usr/bin/env", "/work/es-session-a/x"])
        // The first poll of the new boot carried the old resume point; the next starts it over.
        let afterSeqs = await source.requests(vm: Self.vm).map(\.afterSeq)
        let rewound = try #require(afterSeqs.lastIndex(of: 3))
        #expect(afterSeqs.dropFirst(rewound + 1).first == 0)
        #expect(pump.mapper(vm: Self.vm)?.bootID == "boot-b")
        #expect(pump.mapper(vm: Self.vm)?.counters.bootChanges == 1)
        pump.close()
    }

    // MARK: 6. Two members

    @Test func twoMembersAreBothNamedOnEveryRecord() async throws {
        let source = activeSource()
        let (sink, pump, observer) = rig(source: source)
        exec(observer, Self.other)
        exec(observer, Self.session)
        #expect(await eventually { sink.environments.count == 2 })
        await source.exec(vm: Self.vm, path: "/usr/bin/ld")
        #expect(await eventually { !sink.esKernels.isEmpty })

        #expect(Set(sink.environments.map(\.0)) == [Self.session, Self.other])
        #expect(sink.environments.allSatisfy { $0.1.gate == "es:active" })
        // Each member's environment carries its own roots.
        let roots = Dictionary(uniqueKeysWithValues: sink.environments.map { ($0.0, $0.1.roots) })
        #expect(roots[Self.other] == [.init(path: "/work/es-session-b", scope: .known(.worktree))])
        // Sorted, so the node files under the first and marks the other as sharing the subject.
        #expect(sink.esKernels.flatMap(\.records).first?.sessions == [Self.session, Self.other])
        pump.close()
    }

    // MARK: 7. Stop

    @Test func theEnginesStopEndsPollingAndALaterStartEvaluatesAgain() async throws {
        let source = activeSource()
        let (sink, pump, observer) = rig(source: source)
        exec(observer)
        #expect(await eventually { await source.drainCount >= 2 })

        observer.containerStopped(container: Self.vm, generation: nil)
        #expect(await eventually { !pump.isPolling(vm: Self.vm) })
        #expect(pump.vmNames.isEmpty)
        // The stop itself passed through.
        #expect(sink.environments.last?.1.gate == "stopped")
        try await Task.sleep(for: .milliseconds(20))
        let polls = await source.drainCount
        try await Task.sleep(for: .milliseconds(30))
        #expect(await source.drainCount == polls)

        exec(observer)
        #expect(await eventually { await source.statusCalls == 2 })
        #expect(await eventually { sink.environments.last?.1.gate == "es:active" })
        #expect(pump.isPolling(vm: Self.vm))
        pump.close()
        #expect(await eventually { !pump.isPolling(vm: Self.vm) })
        #expect(pump.vmNames.isEmpty)
    }

    @Test func closeStopsPollingButStillForwards() async throws {
        let source = activeSource()
        let (sink, pump, observer) = rig(source: source)
        exec(observer)
        #expect(await eventually { await source.drainCount >= 1 })
        pump.close()
        try await Task.sleep(for: .milliseconds(20))
        let polls = await source.drainCount
        let environments = sink.environments.count
        exec(observer, Self.other)
        try await Task.sleep(for: .milliseconds(30))
        #expect(await source.drainCount == polls)
        #expect(sink.environments.count == environments)
        #expect(sink.observations.last.map { if case .kernel = $0 { true } else { false } } == true)
    }

    // MARK: 8. Pass-through

    @Test func everythingElsePassesThroughUnchanged() async throws {
        let source = activeSource()
        let sink = RecordingObservationSink()
        let pump = VMGuestEndpointSecurityPump(
            downstream: sink, source: source, capability: FakeVMGuestEndpointSecuritySource.capability,
            roots: Self.roots)
        let container = HydrangeaTraceEnvironmentRef(.container, id: "ctr")
        let input: [HydrangeaTraceObservation] = [
            .agent(sessionID: Self.session, signal: .runStarted, atMs: 1),
            .kernel(
                container: "ctr", generation: "engine:3",
                records: [Self.engineRecord(session: Self.session)], atMs: 2),
            .kernel(
                container: "ctr", generation: "g1",
                records: [Self.engineRecord(session: Self.other, seq: 9)], atMs: 3),
            // A mac VM's record that is not the engine's teaches no member.
            .kernel(
                container: Self.environmentID, generation: "es:boot-a",
                records: [Self.engineRecord(session: Self.session)], atMs: 4),
            .shell(sessionID: Self.session, environment: container, events: [.object([:])], atMs: 5),
            .environment(
                sessionID: Self.session,
                environment: HydrangeaTraceEnvironment(
                    environment: container, coverage: .none, gate: "stopped"),
                atMs: 6),
            .loss(sessionIDs: [], source: .kernel, reason: .deliverySink, count: 2, atMs: 7),
            .binding(container: "ctr", generation: "g1", execID: "e", cgroupID: 1, subjectID: 2),
        ]
        for item in input { pump.observe(item) }
        #expect(sink.observations == input)
        #expect(pump.vmNames.isEmpty)
        try await Task.sleep(for: .milliseconds(20))
        #expect(await source.statusCalls == 0)
        #expect(await source.drainCount == 0)
    }

    // MARK: Leases

    @Test func aHostedVMsRecordsGoToTheLeaseTapAsGateEvents() async throws {
        actor Delivered {
            var events: [HydrangeaTraceEvent] = []
            func add(_ batch: [HydrangeaTraceEvent]) { events += batch }
        }
        let delivered = Delivered()
        let lease = UUID()
        let owner = SessionID(rawValue: "lease-owner")
        let tap = LeaseGuestTraceTap(host: { "grantor" }, sink: { id, events in
            guard id == lease else { return false }
            await delivered.add(events)
            return true
        })
        tap.host(guest: Self.vm, as: LeaseHostedWorkspace(
            leaseID: lease, owner: owner, workspaceClass: .macOSVM, guestWorktree: "/work/leased"))
        let source = activeSource()
        await source.write(vm: Self.vm, path: "/work/leased/out.txt", op: .create)
        let (sink, pump, observer) = rig(source: source, leaseTap: tap)
        exec(observer, owner)

        #expect(await eventually {
            await delivered.events.contains { $0.body.type == "fileWrite" }
        })
        let events = await delivered.events
        let write = try #require(events.first { $0.body.type == "fileWrite" })
        #expect(write.sessionID == owner)
        #expect(write.attribution.environment == HydrangeaTraceEnvironmentRef(.macVM, id: Self.vm))
        #expect(write.attribution.sourceGeneration == "es:boot-a" && write.attribution.sourceSeq == 1)
        #expect(write.attribution.coverage == .macGuestEndpointSecurity)
        guard case .fileWrite(let body) = write.body else { return }
        #expect(body.scope == .worktree && body.op == .create)
        // The ES environment replaced the launcher's shell-only one for the lease.
        let gates = events.compactMap { event -> String? in
            guard case .environment(let environment) = event.body else { return nil }
            return environment.gate
        }
        #expect(gates.last == "es:active")
        // None of it reached the host's own trace; the engine's exec did.
        #expect(sink.esKernels.isEmpty && sink.environments.isEmpty)
        #expect(sink.observations.count == 1)
        pump.close()
    }
}
