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

    // MARK: nameResolution

    // MARK: Bindings

}
