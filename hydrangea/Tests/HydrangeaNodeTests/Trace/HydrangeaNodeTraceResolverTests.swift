import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTrace
import Testing

@testable import HydrangeaNode

/// G1: the guest's resolver answers and exec bindings, as the node ingests them
/// (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §2.3, §5.2).
@Suite("Hydrangea node trace resolver", .serialized)
struct HydrangeaNodeTraceResolverTests {
    static let session = HydrangeaNodeTraceTests.session
    static let other = HydrangeaNodeTraceTests.other

    static func answer(
        _ qname: String, _ addresses: [String], cname: [String] = [], ttl: UInt32 = 60, rcode: Int = 0
    ) -> HydrangeaTraceResolverAnswer {
        HydrangeaTraceResolverAnswer(
            qname: qname, cnameChain: cname, addresses: addresses, ttlSeconds: ttl, rcode: rcode)
    }

    static func connect(
        seq: UInt64, to address: String, cgroup: UInt64 = 70, sessions: [SessionID] = [session]
    ) -> HydrangeaTraceKernelRecord {
        HydrangeaTraceKernelRecord(
            seq: seq, subjectID: 7, cgroupID: cgroup, dropped: 0, pid: 4_242, type: .known(.connect),
            action: "observed", aux: 443, comm: "curl", path: "tcp4 \(address):443", sessions: sessions)
    }

    static func connects(_ events: [HydrangeaTraceEvent]) -> [HydrangeaTraceNetworkConnect] {
        events.compactMap { event -> HydrangeaTraceNetworkConnect? in
            guard case .networkConnect(let connect) = event.body else { return nil }
            return connect
        }
    }

    static func nameResolutions(_ events: [HydrangeaTraceEvent]) -> [HydrangeaTraceNameResolution] {
        events.compactMap { event -> HydrangeaTraceNameResolution? in
            guard case .nameResolution(let resolution) = event.body else { return nil }
            return resolution
        }
    }

    /// A session with a tool call open from `t0`, so events placed now charge step 0.
    static func openStep(_ session: SessionID, at t0: UInt64) -> [HydrangeaTraceObservation] {
        [
            .agent(sessionID: session, signal: .runStarted, atMs: t0),
            .agent(
                sessionID: session, signal: .toolCallStarted(toolCallID: "call-1", toolName: "Bash"),
                atMs: t0 + 1),
        ]
    }

    // MARK: The join

    @Test func aConnectToAnAnsweredAddressNamesItsHost() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        await trace.process(
            Self.openStep(Self.session, at: t0) + [
                .resolver(
                    container: "ctr", generation: "g1", sourceSeq: 4,
                    answer: Self.answer(
                        "example.com", ["93.184.216.34"], cname: ["edge.example.net"], ttl: 120),
                    atMs: t0 + 2),
                .kernel(
                    container: "ctr", generation: "g1",
                    records: [Self.connect(seq: 5, to: "93.184.216.34")], atMs: t0 + 3),
            ])
        let connect = try #require(Self.connects(try await HydrangeaNodeTraceTests.stored(trace)).first)
        #expect(connect.hostname == "example.com")
        #expect(connect.hostnameBasis == .known(.exactAnswer))
        #expect(connect.candidates == nil)
        let diagnostics = await trace.diagnostics
        #expect(diagnostics.resolverAnswers == 1 && diagnostics.ignoredObservations == 0)
    }

    @Test func aConnectOrderedBeforeTheAnswerIsNotNamedByIt() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        // The kernel record's seq is at or below the answer's high-water mark: it was delivered
        // before the answer was emitted, so it cannot have used it.
        await trace.process(
            Self.openStep(Self.session, at: t0) + [
                .resolver(
                    container: "ctr", generation: "g1", sourceSeq: 9,
                    answer: Self.answer("example.com", ["93.184.216.34"]), atMs: t0 + 2),
                .kernel(
                    container: "ctr", generation: "g1",
                    records: [Self.connect(seq: 9, to: "93.184.216.34")], atMs: t0 + 3),
            ])
        let connect = try #require(Self.connects(try await HydrangeaNodeTraceTests.stored(trace)).first)
        #expect(connect.hostname == nil && connect.hostnameBasis == .known(.none))
    }

    @Test func severalNamesForOneAddressAreAmbiguousAndAnExpiredOneIsStale() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        await trace.process(
            Self.openStep(Self.session, at: t0) + [
                .resolver(
                    container: "ctr", generation: "g1", sourceSeq: 1,
                    answer: Self.answer("a.example", ["198.51.100.7"], ttl: 60), atMs: t0 + 2),
                .resolver(
                    container: "ctr", generation: "g1", sourceSeq: 2,
                    answer: Self.answer("b.example", ["198.51.100.7"], ttl: 60), atMs: t0 + 3),
                .resolver(
                    container: "ctr", generation: "g1", sourceSeq: 3,
                    answer: Self.answer("old.example", ["203.0.113.9"], ttl: 5), atMs: t0 + 4),
                .kernel(
                    container: "ctr", generation: "g1",
                    records: [Self.connect(seq: 10, to: "198.51.100.7")], atMs: t0 + 5),
                // 20 s on: past old.example's 5 s TTL but inside the 600 s retention.
                .kernel(
                    container: "ctr", generation: "g1",
                    records: [Self.connect(seq: 11, to: "203.0.113.9")], atMs: t0 + 20_000),
            ])
        let connects = Self.connects(try await HydrangeaNodeTraceTests.stored(trace))
        #expect(connects.count == 2)
        #expect(connects[0].hostnameBasis == .known(.ambiguous))
        #expect(connects[0].hostname == "b.example" && connects[0].candidates == ["b.example", "a.example"])
        #expect(connects[1].hostnameBasis == .known(.stale) && connects[1].hostname == "old.example")
    }

    @Test func aNewVmGenerationRetiresThePreviousAnswers() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        await trace.process(
            Self.openStep(Self.session, at: t0) + [
                .resolver(
                    container: "ctr", generation: "g1", sourceSeq: 1,
                    answer: Self.answer("example.com", ["93.184.216.34"]), atMs: t0 + 2),
                // The VM restarted: g2's first report retires g1's table, and a connect in g2 does
                // not inherit g1's names.
                .binding(
                    container: "ctr", generation: "g2", execID: "e1", cgroupID: 70, subjectID: 7),
                .kernel(
                    container: "ctr", generation: "g2",
                    records: [Self.connect(seq: 2, to: "93.184.216.34")], atMs: t0 + 3),
            ])
        let connect = try #require(Self.connects(try await HydrangeaNodeTraceTests.stored(trace)).first)
        #expect(connect.hostname == nil && connect.hostnameBasis == .known(.none))
    }

    @Test func answersAreSharedAcrossTheSessionsOfOneContainer() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        rig.own(Self.other)
        let trace = rig.trace()
        let t0 = rig.nowMs
        // One session's lookup names another's connect: the address-to-name mapping is correct for
        // the address whoever asked (§5.2 shared containers).
        await trace.process(
            Self.openStep(Self.session, at: t0) + Self.openStep(Self.other, at: t0) + [
                .resolver(
                    container: "ctr", generation: "g1", sourceSeq: 1,
                    answer: Self.answer("example.com", ["93.184.216.34"]), atMs: t0 + 2),
                .kernel(
                    container: "ctr", generation: "g1",
                    records: [Self.connect(seq: 2, to: "93.184.216.34", sessions: [Self.other])],
                    atMs: t0 + 3),
            ])
        let connect = try #require(Self.connects(try await HydrangeaNodeTraceTests.stored(trace, Self.other)).first)
        #expect(connect.hostname == "example.com" && connect.hostnameBasis == .known(.exactAnswer))
    }

    // MARK: nameResolution

    @Test func anAnswerNoConnectUsedBecomesANameResolutionInTheOpenStepsSession() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        rig.own(Self.other)
        let trace = rig.trace()
        let t0 = rig.nowMs
        // Both sessions are known members of the container; only `session` has a step open.
        await trace.process(
            Self.openStep(Self.session, at: t0) + [
                .agent(sessionID: Self.other, signal: .runStarted, atMs: t0),
                .kernel(
                    container: "ctr", generation: "g1",
                    records: [
                        HydrangeaNodeTraceTests.kernel(
                            seq: 1, type: .write, path: "/wt/a", sessions: [Self.session, Self.other])
                    ], atMs: t0 + 1),
                // exfil-shaped lookup nobody connects to, and a used one.
                .resolver(
                    container: "ctr", generation: "g1", sourceSeq: 1,
                    answer: Self.answer("c2.leak.example", [], rcode: 3), atMs: t0 + 2),
                .resolver(
                    container: "ctr", generation: "g1", sourceSeq: 1,
                    answer: Self.answer("example.com", ["93.184.216.34"], cname: ["edge.example.net"]),
                    atMs: t0 + 3),
                .kernel(
                    container: "ctr", generation: "g1",
                    records: [Self.connect(seq: 2, to: "93.184.216.34")], atMs: t0 + 4),
            ])
        // Not yet 30 s: nothing is due.
        rig.advance(10_000)
        await trace.tick()
        #expect(Self.nameResolutions(try await HydrangeaNodeTraceTests.stored(trace)).isEmpty)

        rig.advance(25_000)
        await trace.tick()
        let events = try await HydrangeaNodeTraceTests.stored(trace)
        let resolutions = Self.nameResolutions(events)
        #expect(resolutions == [
            HydrangeaTraceNameResolution(qname: "c2.leak.example", answers: [], rcode: 3)
        ])
        // Placed where the lookup happened: step 0 of the session whose step was open then.
        let event = try #require(events.first { $0.body.kind == .nameResolution })
        #expect(event.attribution.step.index == 0 && event.attribution.source == .resolver)
        #expect(event.attribution.environment == HydrangeaTraceEnvironmentRef(.container, id: "ctr"))
        #expect(event.attribution.sourceGeneration == "g1" && event.atMs == t0 + 2)
        // The other member had no step open: the lookup is not stored there.
        #expect(Self.nameResolutions(try await HydrangeaNodeTraceTests.stored(trace, Self.other)).isEmpty)
        // A later tick does not report it twice.
        rig.advance(60_000)
        await trace.tick()
        #expect(Self.nameResolutions(try await HydrangeaNodeTraceTests.stored(trace)).count == 1)
        #expect(await trace.diagnostics.nameResolutions == 1)
    }

    @Test func anUnusedAnswerWithNoSessionKnownForTheContainerIsNotStored() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        await trace.process(
            Self.openStep(Self.session, at: t0) + [
                .resolver(
                    container: "empty-ctr", generation: "g1", sourceSeq: 1,
                    answer: Self.answer("lonely.example", ["192.0.2.1"]), atMs: t0 + 2)
            ])
        rig.advance(40_000)
        await trace.tick()
        #expect(Self.nameResolutions(try await HydrangeaNodeTraceTests.stored(trace)).isEmpty)
    }

    // MARK: Bindings

    @Test func aBindingStampsTheExecOnItsCgroupsLaterEvents() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        func write(_ seq: UInt64, cgroup: UInt64) -> HydrangeaTraceKernelRecord {
            HydrangeaTraceKernelRecord(
                seq: seq, subjectID: 7, cgroupID: cgroup, dropped: 0, pid: 4_242, type: .known(.write),
                action: "observed", aux: 3, comm: "touch", path: "/wt/f\(seq)", sessions: [Self.session])
        }
        await trace.process(
            Self.openStep(Self.session, at: t0) + [
                .binding(container: "ctr", generation: "g1", execID: "exec-9", cgroupID: 70, subjectID: 7),
                // A whole-container binding carries no exec.
                .binding(container: "ctr", generation: "g1", execID: "", cgroupID: 71, subjectID: 8),
                .kernel(
                    container: "ctr", generation: "g1",
                    records: [write(1, cgroup: 70), write(2, cgroup: 71), write(3, cgroup: 72)],
                    atMs: t0 + 2),
            ])
        let subjects = try await HydrangeaNodeTraceTests.stored(trace).compactMap { event in
            event.body.kind == .fileWrite ? event.attribution.subject : nil
        }
        #expect(subjects.map(\.cgroup) == [70, 71, 72])
        #expect(subjects.map(\.execID) == ["exec-9", nil, nil])
        let diagnostics = await trace.diagnostics
        #expect(diagnostics.bindingsRecorded == 2 && diagnostics.ignoredObservations == 0)
    }

    @Test func theBindingTableIsBounded() {
        var table = HydrangeaNodeTrace.BindingTable()
        for id in 1...(UInt64(HydrangeaNodeTrace.maxBindings) + 10) {
            table.bind(cgroupID: id, execID: "e\(id)")
        }
        #expect(table.execs.count == HydrangeaNodeTrace.maxBindings)
        #expect(table.execs[1] == nil && table.execs[11]?.execID == "e11")
        // Re-binding a known cgroup replaces it without evicting another.
        table.bind(cgroupID: 11, execID: "again")
        #expect(table.execs.count == HydrangeaNodeTrace.maxBindings && table.execs[12] != nil)
    }

    @Test func aSubjectWithoutAnExecEncodesExactlyAsBefore() throws {
        let plain = HydrangeaTraceSubject(id: 9, cgroup: 4_242, precision: .known(.lockIdentity))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(decoding: try encoder.encode(plain), as: UTF8.self)
        #expect(!json.contains("execID"))
        #expect(try JSONDecoder().decode(HydrangeaTraceSubject.self, from: Data(json.utf8)) == plain)

        let bound = HydrangeaTraceSubject(
            id: 9, cgroup: 4_242, precision: .known(.exact), execID: "exec-1")
        let boundJSON = try encoder.encode(bound)
        #expect(String(decoding: boundJSON, as: UTF8.self).contains("\"execID\":\"exec-1\""))
        #expect(try JSONDecoder().decode(HydrangeaTraceSubject.self, from: boundJSON) == bound)
    }
}
