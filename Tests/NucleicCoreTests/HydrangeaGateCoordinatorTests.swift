import Foundation
import Testing

@testable import NucleicCore

/// A container VM's gate RPCs, faked: records every applied plan, answers with a canned result or
/// error, and emits whatever batches the test feeds it.
private final class FakeGateTransport: HydrangeaGateTransport, @unchecked Sendable {
    let generationID: String
    private let lock = NSLock()
    private var applied: [HydrangeaGatePlan] = []
    private var subscribeCount = 0
    private let result: Result<HydrangeaGateApplyResult, Error>
    private let batches: AsyncStream<[HydrangeaGateRawEvent]>
    let feed: AsyncStream<[HydrangeaGateRawEvent]>.Continuation

    init(generation: String = "g1", result: Result<HydrangeaGateApplyResult, Error>) {
        generationID = generation
        self.result = result
        (batches, feed) = AsyncStream<[HydrangeaGateRawEvent]>.makeStream()
    }

    var plans: [HydrangeaGatePlan] { lock.withLock { applied } }
    var subscriptions: Int { lock.withLock { subscribeCount } }

    func apply(_ plan: HydrangeaGatePlan) async throws -> HydrangeaGateApplyResult {
        lock.withLock { applied.append(plan) }
        return try result.get()
    }

    func events(onBatch: @Sendable @escaping ([HydrangeaGateRawEvent]) async -> Void) async throws {
        lock.withLock { subscribeCount += 1 }
        for await batch in batches { await onBatch(batch) }
    }
}

private struct Unimplemented: Error, CustomStringConvertible {
    var description: String { "RPCError: unimplemented: Method not found: SetGatePolicy" }
}

private actor LockTable {
    var holds: [HydrangeaGateLockHold] = []
    func set(_ h: [HydrangeaGateLockHold]) { holds = h }
}

private func waitUntil(_ timeoutMs: Int = 2000, _ cond: @Sendable () async -> Bool) async -> Bool {
    var elapsed = 0
    while elapsed < timeoutMs {
        if await cond() { return true }
        try? await Task.sleep(for: .milliseconds(5))
        elapsed += 5
    }
    return await cond()
}

@Suite struct HydrangeaGateCoordinatorTests {
    private let a = SessionID(rawValue: "AAAAAAAA-1111-0000-0000-000000000001")
    private let b = SessionID(rawValue: "BBBBBBBB-1111-0000-0000-000000000002")

    private func descriptor(_ name: String = "phys-1") -> HydrangeaGateContainerDescriptor {
        .init(containerID: name, logicalName: "nucleic-control", kind: .session, writableMounts: ["/ctl"])
    }

    private func coordinator(
        table: LockTable, sink: HydrangeaGateEventSink = .init(), mode: HydrangeaGateMode = .observe
    ) async -> HydrangeaGateCoordinator {
        let c = HydrangeaGateCoordinator(sink: sink, lockDebounce: .milliseconds(10), mode: { mode })
        let a = self.a, b = self.b
        await c.install(HydrangeaGateProviders(
            lockState: { await table.holds },
            session: { sid in
                guard sid == a || sid == b else { return nil }
                return .init(sessionID: sid, lockIdentity: sid,
                             worktree: sid == a ? "/ctl/wt/a" : "/ctl/wt/b", gitDir: nil, domain: "dev")
            },
            scratchOwner: { _ in nil }))
        return c
    }

    private static let supported = HydrangeaGateApplyResult(supported: true, registeredSubjects: 1, mode: "observe")

    /// Start pushes; an exec push carries its binding before returning; a lock change re-pushes
    /// once (debounced); an unchanged table is not re-sent.
    @Test func pushesOnStartExecAndLockChange() async {
        let table = LockTable()
        let gate = await coordinator(table: table)
        let fake = FakeGateTransport(result: .success(Self.supported))

        await gate.containerRunning(descriptor(), transport: fake)
        #expect(fake.plans.count == 1)
        #expect(fake.plans.last?.bindings.isEmpty == true)
        #expect(await gate.status(container: "phys-1") == .active(mode: "observe", subjects: 1))

        // Idempotent per generation.
        await gate.containerRunning(descriptor(), transport: fake)
        #expect(fake.plans.count == 1)

        await gate.willStartExec(container: "phys-1", execID: "exec-a", session: a)
        #expect(fake.plans.count == 2)
        #expect(fake.plans.last?.bindings == [
            .init(containerID: "phys-1", execID: "exec-a", subjectID: HydrangeaGateSubject.id(for: a)),
        ])
        #expect(fake.plans.last?.roots == ["/ctl/wt/a"])

        await gate.willStartExec(container: "phys-1", execID: "exec-b", session: b)
        await table.set([.init(holder: a, domain: "dev", path: "x.swift")])
        // A burst of lock events coalesces into one push.
        for _ in 0..<5 { await gate.lockStateChanged() }
        #expect(await waitUntil { fake.plans.count == 4 })
        try? await Task.sleep(for: .milliseconds(60))
        #expect(fake.plans.count == 4)
        #expect(fake.plans.last?.rules == [
            .lock(path: "/ctl/wt/a/x.swift", holder: HydrangeaGateSubject.id(for: a)),
            .lock(path: "/ctl/wt/b/x.swift", holder: HydrangeaGateSubject.id(for: a)),
        ])

        // Nothing changed: no RPC.
        await gate.repushAll()
        #expect(fake.plans.count == 4)
    }

    /// A stock kernel (`supported == false`) and a `-nucleic5` vminit (RPC unimplemented) both mark
    /// the container unavailable, never subscribe, and stop pushing.
    @Test func unsupportedGuestIsMarkedUnavailableOnce() async {
        let table = LockTable()
        let gate = await coordinator(table: table)

        let stock = FakeGateTransport(
            result: .success(.init(supported: false, registeredSubjects: 0, mode: "unsupported")))
        await gate.containerRunning(descriptor("stock"), transport: stock)
        #expect(await gate.status(container: "stock") == .unavailable("kernel has no hydrangeaos_gate"))

        let old = FakeGateTransport(result: .failure(Unimplemented()))
        await gate.containerRunning(descriptor("nucleic5"), transport: old)
        #expect(await gate.status(container: "nucleic5") == .unavailable("vminit lacks the gate RPCs"))
        #expect(await gate.status(container: "nucleic5")?.description.hasPrefix("gate: unavailable") == true)

        await gate.willStartExec(container: "nucleic5", execID: "e", session: a)
        await table.set([.init(holder: a, domain: "dev", path: "x")])
        await gate.repushAll()
        #expect(old.plans.count == 1)
        #expect(stock.plans.count == 1)
        #expect(old.subscriptions == 0 && stock.subscriptions == 0)
    }

    /// A replaced VM (new generation, same name) starts over: fresh push, fresh stream.
    @Test func newGenerationReattaches() async {
        let gate = await coordinator(table: LockTable())
        let first = FakeGateTransport(generation: "g1", result: .success(Self.supported))
        await gate.containerRunning(descriptor(), transport: first)
        let second = FakeGateTransport(generation: "g2", result: .success(Self.supported))
        await gate.containerRunning(descriptor(), transport: second)
        #expect(first.plans.count == 1)
        #expect(second.plans.count == 1)
        #expect(await waitUntil { second.subscriptions == 1 })

        await gate.containerStopped("phys-1")
        #expect(await gate.status(container: "phys-1") == nil)
    }

    /// Events from the guest are attributed by subject and fanned out to the sink as typed events.
    @Test func deliversTypedEventsToTheSink() async {
        let sink = HydrangeaGateEventSink(capacity: 8)
        let gate = await coordinator(table: LockTable(), sink: sink)
        let fake = FakeGateTransport(result: .success(Self.supported))
        await gate.containerRunning(descriptor(), transport: fake)
        await gate.willStartExec(container: "phys-1", execID: "exec-a", session: a)
        #expect(await waitUntil { fake.subscriptions == 1 })

        fake.feed.yield([
            .init(seq: 1, subjectID: HydrangeaGateSubject.id(for: a), dropped: 3, pid: 10, kind: .write,
                  action: .wouldDeny, aux: 1, comm: "python3", path: "/ctl/wt/a/x.swift"),
            .init(seq: 2, subjectID: 12345, pid: 11, kind: .exec, action: .observed, comm: "sh", path: "/bin/sh"),
        ])
        var it = sink.stream.makeAsyncIterator()
        let batch = await it.next()
        #expect(batch?.count == 2)
        #expect(batch?.first?.containerID == "nucleic-control")
        #expect(batch?.first?.sessionID == a)
        #expect(batch?.first?.verdict == .wouldDeny)
        #expect(batch?.first?.writeOperation == .openForWrite)
        #expect(batch?.last?.sessionID == nil)
        #expect(batch?.last?.kind == .exec)
        #expect(await gate.guestDroppedEvents(container: "phys-1") == 3)
    }

    /// Nobody consuming: the sink keeps only its newest batches and counts what it shed.
    @Test func sinkDropsWithACounterInsteadOfGrowing() {
        let sink = HydrangeaGateEventSink(capacity: 2)
        let event = HydrangeaGateEvent(
            containerID: "c", sessionID: nil, kind: .exec, target: "/bin/true", verdict: .observed,
            timestamp: Date(), seq: 0, pid: 1, command: "true")
        for _ in 0..<5 { sink.yield([event, event, event]) }
        #expect(sink.droppedBatches == 3)
        #expect(sink.droppedEvents == 9)
    }

    /// `off` pushes an empty table (the kill switch) and attaches no stream.
    @Test func offModeDisables() async {
        let gate = await coordinator(table: LockTable(), mode: .off)
        let fake = FakeGateTransport(result: .success(.init(supported: true, registeredSubjects: 0, mode: "off")))
        await gate.containerRunning(descriptor(), transport: fake)
        #expect(fake.plans == [HydrangeaGatePlan(mode: .off)])
        #expect(await gate.status(container: "phys-1") == .disabled)
        await gate.willStartExec(container: "phys-1", execID: "e", session: a)
        #expect(fake.plans.count == 1)
        #expect(fake.subscriptions == 0)
    }
}
