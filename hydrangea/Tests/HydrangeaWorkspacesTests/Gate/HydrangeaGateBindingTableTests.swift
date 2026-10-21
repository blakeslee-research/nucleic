import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaWorkspaces

/// A5 pre-publish half: the coordinator's binding table, fed fake record streams.
@Suite("Gate binding table (C3 A5)")
struct HydrangeaGateBindingTableTests {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func answer(
        _ qname: String, _ addresses: [String], after: UInt64, ttl: UInt32 = 60, rcode: UInt32 = 0,
        qtype: UInt32 = 1
    ) -> HydrangeaGateResolverRecord {
        .init(
            afterSeq: after, qname: qname, qtype: qtype, cnameChain: [], addresses: addresses,
            ttlSeconds: ttl, rcode: rcode)
    }

    private func connect(
        _ target: String, seq: UInt64, pid: UInt32 = 10, cgroup: UInt64? = 5, at: Date? = nil,
        kind: HydrangeaGateEvent.Kind = .connect
    ) -> HydrangeaGateEvent {
        .init(
            containerID: "ws", sessionID: nil, kind: kind, target: target, verdict: .observed,
            timestamp: at ?? t0, seq: seq, pid: pid, command: "curl", cgroupID: cgroup)
    }

    @Test func answerBeforeConnectNamesIt() {
        var table = HydrangeaGateBindingTable()
        table.ingest(.resolver(answer("Example.COM.", ["93.184.215.14"], after: 3)), at: t0)
        let named = table.observe(connect("tcp4 93.184.215.14:443", seq: 4), at: t0)
        #expect(named == HydrangeaGateNameResolution(hostname: "example.com", basis: .exactAnswer))
        #expect(table.contacts(pid: 10).map(\.address) == ["93.184.215.14"])
    }

    @Test func streamOrderNotArrivalOrderDecides() {
        var table = HydrangeaGateBindingTable()
        // A connect at seq 4 cannot be named by an answer emitted after seq 4.
        table.ingest(.resolver(answer("late.example", ["1.1.1.1"], after: 4)), at: t0)
        #expect(table.observe(connect("tcp4 1.1.1.1:80", seq: 4), at: t0) == nil)
        #expect(table.observe(connect("tcp4 1.1.1.1:80", seq: 5), at: t0)?.hostname == "late.example")
    }

    @Test func interleavedAnswersAndEvents() {
        var table = HydrangeaGateBindingTable()
        table.ingest(.binding(.init(containerID: "p", execID: "e1", cgroupID: 5, subjectID: 7)), at: t0)
        table.ingest(.resolver(answer("a.example", ["1.1.1.1"], after: 1)), at: t0)
        #expect(table.observe(connect("tcp4 1.1.1.1:443", seq: 2), at: t0)?.hostname == "a.example")
        table.ingest(.resolver(answer("b.example", ["2.2.2.2", "2606:4700::1"], after: 2)), at: t0)
        #expect(table.observe(connect("tcp4 2.2.2.2:443", seq: 3), at: t0)?.hostname == "b.example")
        #expect(table.observe(connect("tcp6 [2606:4700::1]:443", seq: 4), at: t0)?.hostname == "b.example")
        #expect(table.binding(cgroupID: 5)?.subjectID == 7)
        #expect(table.binding(cgroupID: 5)?.execID == "e1")
        #expect(table.contacts(pid: 10).count == 3)
    }

    @Test func severalNamesAreAmbiguousNewestFirst() {
        var table = HydrangeaGateBindingTable()
        table.ingest(.resolver(answer("old.example", ["9.9.9.9"], after: 1)), at: t0)
        table.ingest(.resolver(answer("new.example", ["9.9.9.9"], after: 2)), at: t0)
        let named = table.observe(connect("tcp4 9.9.9.9:443", seq: 3), at: t0)
        #expect(named == HydrangeaGateNameResolution(
            hostname: "new.example", basis: .ambiguous, candidates: ["new.example", "old.example"]))
    }

    @Test func ttlExpiryGoesStaleThenForgotten() {
        var table = HydrangeaGateBindingTable()
        table.ingest(.resolver(answer("ttl.example", ["3.3.3.3"], after: 1, ttl: 30)), at: t0)
        let fresh = table.observe(connect("tcp4 3.3.3.3:443", seq: 2), at: t0.addingTimeInterval(29))
        #expect(fresh?.basis == .exactAnswer)
        // Past the TTL, within the 600 s retention: still named, as stale.
        let stale = table.observe(connect("tcp4 3.3.3.3:443", seq: 3), at: t0.addingTimeInterval(120))
        #expect(stale == HydrangeaGateNameResolution(hostname: "ttl.example", basis: .stale))
        // Past the retention: gone, and the address is dropped from the table.
        #expect(table.observe(connect("tcp4 3.3.3.3:443", seq: 4), at: t0.addingTimeInterval(601)) == nil)
        #expect(table.addressCount == 0)
    }

    @Test func longTTLOutlivesMinimumRetention() {
        var table = HydrangeaGateBindingTable()
        table.ingest(.resolver(answer("long.example", ["4.4.4.4"], after: 1, ttl: 3_600)), at: t0)
        let named = table.observe(connect("tcp4 4.4.4.4:443", seq: 2), at: t0.addingTimeInterval(1_800))
        #expect(named?.basis == .exactAnswer)
    }

    @Test func failedAndNonAddressAnswersAreIgnored() {
        var table = HydrangeaGateBindingTable()
        table.ingest(.resolver(answer("nx.example", [], after: 1, rcode: 3)), at: t0)
        table.ingest(.resolver(answer("fail.example", ["5.5.5.5"], after: 1, rcode: 2)), at: t0)
        table.ingest(.resolver(answer("mx.example", ["5.5.5.5"], after: 1, qtype: 15)), at: t0)
        #expect(table.ignoredAnswers == 3)
        #expect(table.addressCount == 0)
        #expect(table.observe(connect("tcp4 5.5.5.5:25", seq: 2), at: t0) == nil)
    }

    @Test func pidReuseDoesNotInheritNames() {
        var table = HydrangeaGateBindingTable()
        table.ingest(.resolver(answer("a.example", ["1.1.1.1"], after: 1)), at: t0)
        #expect(table.observe(connect("tcp4 1.1.1.1:443", seq: 2, pid: 77), at: t0) != nil)
        #expect(table.contacts(pid: 77).count == 1)
        // The pid is exec'd again (the old process exited, the number was reused).
        _ = table.observe(connect("/usr/bin/ssh", seq: 3, pid: 77, kind: .exec), at: t0)
        #expect(table.contacts(pid: 77).isEmpty)

        // Same pid number under a different cgroup is a different process too.
        #expect(table.observe(connect("tcp4 1.1.1.1:443", seq: 4, pid: 77, cgroup: 5), at: t0) != nil)
        _ = table.observe(connect("tcp4 8.8.8.8:53", seq: 5, pid: 77, cgroup: 6), at: t0)
        #expect(table.contacts(pid: 77).isEmpty)
    }

    @Test func nonIPConnectsAreNotNamed() {
        var table = HydrangeaGateBindingTable()
        table.ingest(.resolver(answer("a.example", ["unix"], after: 1)), at: t0)
        #expect(table.observe(connect("unix /run/x.sock", seq: 2), at: t0) == nil)
        #expect(table.observe(connect("af=40", seq: 3), at: t0) == nil)
    }

    @Test func tablesAreBounded() {
        var table = HydrangeaGateBindingTable()
        for i in 0..<(HydrangeaGateBindingTable.maxAddresses + 10) {
            table.ingest(.resolver(answer("h\(i).example", ["10.0.\(i / 256).\(i % 256)"], after: 1)), at: t0)
        }
        #expect(table.addressCount == HydrangeaGateBindingTable.maxAddresses)
        // The least recently answered went first.
        #expect(table.observe(connect("tcp4 10.0.0.0:1", seq: 9), at: t0) == nil)
        for i in 0..<(HydrangeaGateBindingTable.maxCgroups + 5) {
            table.ingest(.binding(.init(containerID: "p", execID: nil, cgroupID: UInt64(i), subjectID: 1)), at: t0)
        }
        #expect(table.cgroupCount == HydrangeaGateBindingTable.maxCgroups)
        #expect(table.binding(cgroupID: 0) == nil)
        #expect(table.binding(cgroupID: UInt64(HydrangeaGateBindingTable.maxCgroups + 4)) != nil)
    }
}

// MARK: Coordinator

private final class RecordsTransport: HydrangeaGateTransport, @unchecked Sendable {
    let generationID: String
    private let stream: AsyncStream<[HydrangeaGateStreamRecord]>
    let feed: AsyncStream<[HydrangeaGateStreamRecord]>.Continuation

    init(generation: String = "g1") {
        generationID = generation
        (stream, feed) = AsyncStream<[HydrangeaGateStreamRecord]>.makeStream()
    }

    func apply(_ plan: HydrangeaGatePlan) async throws -> HydrangeaGateApplyResult {
        .init(supported: true, registeredSubjects: 0, mode: "observe")
    }

    func events(onBatch: @Sendable @escaping ([HydrangeaGateRawEvent]) async -> Void) async throws {
        try await records { for case .events(let batch) in $0 { await onBatch(batch) } }
    }

    func records(onRecords: @Sendable @escaping ([HydrangeaGateStreamRecord]) async -> Void)
        async throws
    {
        for await chunk in stream { await onRecords(chunk) }
    }
}

@Suite("Gate coordinator records (C3 A5)")
struct HydrangeaGateCoordinatorRecordsTests {
    private func rawConnect(_ target: String, seq: UInt64, pid: UInt32 = 10) -> HydrangeaGateRawEvent {
        .init(
            seq: seq, subjectID: 1, cgroupID: 5, pid: pid, kind: .connect, action: .observed, aux: 443,
            comm: "curl", path: target)
    }

    private func started() async -> (HydrangeaGateCoordinator, RecordsTransport, HydrangeaGateEventSink) {
        let sink = HydrangeaGateEventSink()
        let gate = HydrangeaGateCoordinator(
            scratchNamePrefix: "ws-scr-", sink: sink, lockDebounce: .milliseconds(10),
            mode: { .observe })
        await gate.install(HydrangeaGateProviders(
            lockState: { [] }, session: { _ in nil }, scratchOwner: { _ in nil }))
        let transport = RecordsTransport()
        await gate.containerRunning(
            .init(containerID: "phys", logicalName: "ws", kind: .session, writableMounts: []),
            transport: transport)
        return (gate, transport, sink)
    }

    /// Interleaved records reach the table in order, and the connect that follows an answer is
    /// delivered named; one that precedes it, or goes elsewhere, is not.
    @Test func connectIsEnrichedFromTheStream() async {
        let (gate, transport, sink) = await started()
        var iterator = sink.stream.makeAsyncIterator()
        transport.feed.yield([
            .binding(.init(containerID: "phys", execID: "e1", cgroupID: 5, subjectID: 1)),
            .events([rawConnect("tcp4 1.2.3.4:443", seq: 1)]),
            .resolver(.init(
                afterSeq: 1, qname: "example.com", qtype: 1, cnameChain: [],
                addresses: ["1.2.3.4"], ttlSeconds: 60, rcode: 0)),
            .events([rawConnect("tcp4 1.2.3.4:443", seq: 2), rawConnect("tcp4 8.8.8.8:53", seq: 3)]),
        ])
        var delivered: [HydrangeaGateEvent] = []
        while delivered.count < 3, let batch = await iterator.next() { delivered += batch }
        #expect(delivered.map(\.seq) == [1, 2, 3])
        #expect(delivered[0].resolution == nil)
        #expect(delivered[1].resolution == HydrangeaGateNameResolution(
            hostname: "example.com", basis: .exactAnswer))
        #expect(delivered[2].resolution == nil)
        let table = await gate.bindingTable(container: "phys")
        #expect(table?.binding(cgroupID: 5)?.execID == "e1")
        #expect(table?.contacts(pid: 10).count == 1)
        transport.feed.finish()
    }

    /// With no resolver records (capture off) nothing is ever named and events pass unchanged.
    @Test func noResolverRecordsMeansNoNames() async {
        let (gate, transport, sink) = await started()
        var iterator = sink.stream.makeAsyncIterator()
        transport.feed.yield([.events([rawConnect("tcp4 1.2.3.4:443", seq: 1)])])
        let batch = await iterator.next()
        #expect(batch?.first?.resolution == nil)
        #expect(await gate.bindingTable(container: "phys")?.addressCount == 0)
        transport.feed.finish()
    }
}
