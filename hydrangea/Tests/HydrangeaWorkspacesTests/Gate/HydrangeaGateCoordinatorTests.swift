import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaWorkspaces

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

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func add(_ line: String) { lock.withLock { stored.append(line) } }
    var all: [String] { lock.withLock { stored } }
}

/// A host delegate implemented as a type (not closures): only the three required inputs, so the
/// defaulted ones report nothing.
private struct MinimalDelegate: HydrangeaGateDelegate {
    let table: LockTable
    let known: [SessionID: HydrangeaGateSessionInfo]
    func lockState() async -> [HydrangeaGateLockHold] { await table.holds }
    func session(_ id: SessionID) async -> HydrangeaGateSessionInfo? { known[id] }
    func scratchOwner(short: String) async -> SessionID? { nil }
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

@Suite("Kernel gate coordinator")
struct HydrangeaGateCoordinatorTests {
    private let a = SessionID(rawValue: "AAAAAAAA-1111-0000-0000-000000000001")
    private let b = SessionID(rawValue: "BBBBBBBB-1111-0000-0000-000000000002")

    private func descriptor(_ name: String = "phys-1") -> HydrangeaGateContainerDescriptor {
        .init(containerID: name, logicalName: "ws-control", kind: .session, writableMounts: ["/ctl"])
    }

    private func info(_ sid: SessionID) -> HydrangeaGateSessionInfo {
        .init(sessionID: sid, lockIdentity: sid,
              worktree: sid == a ? "/ctl/wt/a" : "/ctl/wt/b", gitDir: nil, domain: "dev")
    }

    private func coordinator(
        table: LockTable, sink: HydrangeaGateEventSink = .init(), mode: WorkspaceGateMode = .observe,
        log: HydrangeaGateLog = .silent
    ) async -> HydrangeaGateCoordinator {
        let c = HydrangeaGateCoordinator(
            scratchNamePrefix: "ws-scr-", sink: sink, lockDebounce: .milliseconds(10), log: log,
            mode: { mode })
        let a = self.a, b = self.b
        let known = [a: info(a), b: info(b)]
        await c.install(HydrangeaGateProviders(
            lockState: { await table.holds },
            session: { sid in known[sid] },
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

    /// A stock kernel (`supported == false`) and a vminit without the gate RPCs (unimplemented)
    /// both mark the container unavailable, never subscribe, stop pushing, and log once.
    @Test func unsupportedGuestIsMarkedUnavailableOnce() async {
        let table = LockTable()
        let lines = Lines()
        let gate = await coordinator(
            table: table, log: HydrangeaGateLog { level, message in lines.add("\(level) \(message)") })

        let stock = FakeGateTransport(
            result: .success(.init(supported: false, registeredSubjects: 0, mode: "unsupported")))
        await gate.containerRunning(descriptor("stock"), transport: stock)
        #expect(await gate.status(container: "stock") == .unavailable("kernel has no hydrangeaos_gate"))

        let old = FakeGateTransport(result: .failure(Unimplemented()))
        await gate.containerRunning(
            .init(containerID: "old", logicalName: "ws-old", kind: .session, writableMounts: []),
            transport: old)
        #expect(await gate.status(container: "old") == .unavailable("vminit lacks the gate RPCs"))
        #expect(await gate.status(container: "old")?.description.hasPrefix("gate: unavailable") == true)

        await gate.willStartExec(container: "old", execID: "e", session: a)
        await table.set([.init(holder: a, domain: "dev", path: "x")])
        await gate.repushAll()
        #expect(old.plans.count == 1)
        #expect(stock.plans.count == 1)
        #expect(old.subscriptions == 0 && stock.subscriptions == 0)
        #expect(lines.all == [
            "notice GATETRACE ws-control: gate: unavailable — kernel has no hydrangeaos_gate; running ungated",
            "notice GATETRACE ws-old: gate: unavailable — vminit lacks the gate RPCs; running ungated",
        ])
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
        #expect(batch?.first?.containerID == "ws-control")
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

    /// The mode comes from the host's live policy, read at every push.
    @Test func modeFollowsTheLivePolicy() async {
        let policy = PolicyBox()
        let gate = HydrangeaGateCoordinator(
            naming: WorkspaceNaming(prefix: "ws", channelSuffix: "", nonReleaseSuffixes: []),
            policy: { policy.value })
        await gate.install(MinimalDelegate(table: LockTable(), known: [a: info(a)]))
        let fake = FakeGateTransport(result: .success(Self.supported))
        await gate.containerRunning(descriptor(), transport: fake)
        #expect(fake.plans.last?.mode == .observe)
        policy.set(.enforce)
        await gate.willStartExec(container: "phys-1", execID: "e", session: a)
        #expect(fake.plans.last?.mode == .enforce)
        policy.set(.off)
        await gate.repushAll()
        #expect(fake.plans.last == HydrangeaGatePlan(mode: .off))
        #expect(await gate.status(container: "phys-1") == .disabled)
    }

    /// A delegate implementing only the required inputs reports no credentials, no shared roots
    /// and no environment, and a host's scratch prefix classifies a scratch box by its name.
    @Test func minimalDelegateAndScratchPrefix() async {
        let gate = HydrangeaGateCoordinator(scratchNamePrefix: "ws-scr-", mode: { .observe })
        let owner = a
        await gate.install(HydrangeaGateProviders(
            lockState: { [] }, session: { _ in nil },
            scratchOwner: { short in short == "aaaaaaaa" ? owner : nil }))
        let fake = FakeGateTransport(result: .success(Self.supported))
        await gate.containerRunning(
            .init(containerID: "p", logicalName: "ws-scr-aaaaaaaa-box", kind: .session, writableMounts: ["/m"]),
            transport: fake)
        #expect(fake.plans.last?.bindings == [
            .init(containerID: "p", execID: nil, subjectID: HydrangeaGateSubject.id(for: a)),
        ])
        #expect(fake.plans.last?.roots == ["/m"])

        let plain = HydrangeaGateCoordinator(scratchNamePrefix: "ws-scr-", mode: { .observe })
        await plain.install(MinimalDelegate(table: LockTable(), known: [a: info(a)]))
        let other = FakeGateTransport(result: .success(Self.supported))
        await plain.containerRunning(descriptor(), transport: other)
        await plain.willStartExec(container: "phys-1", execID: "e", session: a)
        #expect(other.plans.last?.roots == ["/ctl/wt/a"])
        #expect(other.plans.last?.rules.isEmpty == true)
    }

    /// The coordinator is an engine's exec gate.
    @Test func coordinatorIsTheExecGate() async {
        let gate = await coordinator(table: LockTable())
        let execGate: any WorkspaceExecGate = gate
        let fake = FakeGateTransport(result: .success(Self.supported))
        await gate.containerRunning(descriptor(), transport: fake)
        await execGate.willStartExec(container: "phys-1", execID: "exec-a", session: a)
        #expect(fake.plans.last?.bindings.count == 1)
        await execGate.containerStopped("phys-1")
        #expect(await gate.status(container: "phys-1") == nil)
    }

    /// The engine attachment hands a started container to the coordinator over the engine's own
    /// transport, and attaches nothing for an engine without a gate.
    @Test func engineAttachmentUsesTheEngineTransport() async {
        let gate = await coordinator(table: LockTable())
        let fake = FakeGateTransport(result: .success(Self.supported))
        let spec = ContainerSpec(
            name: "ws-control", image: "img",
            mounts: [.init(host: "/h", container: "/ctl", readOnly: false)],
            workdir: "/w", env: [:], idleTimeout: 60, agentHomeStaging: "/s", agentHomeWritable: "/h")

        await HydrangeaGateEngineAttachment(coordinator: gate, engine: GatelessEngine())
            .containerStarted(spec, physicalName: "phys-1")
        #expect(await gate.status(container: "phys-1") == nil)

        await HydrangeaGateEngineAttachment(coordinator: gate, engine: GatedEngine(transport: fake))
            .containerStarted(spec, physicalName: "phys-1")
        #expect(await gate.status(container: "phys-1") == .active(mode: "observe", subjects: 1))
        #expect(await gate.statusByLogicalName() == ["ws-control": .active(mode: "observe", subjects: 1)])
        #expect(fake.plans.count == 1)
    }
}

private final class PolicyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var policy = WorkspacePolicy()
    var value: WorkspacePolicy { lock.withLock { policy } }
    func set(_ mode: WorkspaceGateMode) { lock.withLock { policy.gate.mode = mode } }
}

/// An engine with every requirement inert; the gate transport is the defaulted one (none).
private struct GatelessEngine: ContainerWorkspaceEngine {
    var kind: WorkspaceEngineKind { "test.gateless" }
    func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
    func reconcileDisk(keep: WorkspaceKeepSet) async {}
    func reclaimMemoryNow() async {}
    func stopAllForRelocation() async {}
    func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        WorkspaceStarted(name: spec.name, hostGateway: nil, generation: 0)
    }
    func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        throw CancellationError()
    }
    func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
        async -> (exitCode: Int32, output: String)?
    { nil }
    func stop(name: String) async {}
    func restart(name: String) async -> Bool { true }
    func remove(name: String) async -> Bool { true }
    func isRunning(_ name: String) async -> Bool { false }
    func containerExists(_ name: String) async -> Bool { false }
    func list() async -> [String] { [] }
    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? { nil }
    func currentDownloadProgress() async -> WorkspaceDownloadProgress? { nil }
    func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe { .responsive }
    func resetNetwork() async {}
    func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
        WorkspaceExitDiagnosis(running: false, oomKills: nil, sample: nil)
    }
    func removeDefaultRootfs() async {}
    func prefetchDefaultImage() async {}
    func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus { .upToDate }
}

/// The same engine with a guest gate.
private struct GatedEngine: ContainerWorkspaceEngine {
    let transport: FakeGateTransport
    private let base = GatelessEngine()
    var kind: WorkspaceEngineKind { "test.gated" }
    func gateTransport(name: String) async -> (any HydrangeaGateTransport)? { transport }
    func probe() async -> WorkspaceHostProfile { await base.probe() }
    func reconcileDisk(keep: WorkspaceKeepSet) async {}
    func reclaimMemoryNow() async {}
    func stopAllForRelocation() async {}
    func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        try await base.ensureRunning(spec)
    }
    func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        throw CancellationError()
    }
    func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
        async -> (exitCode: Int32, output: String)?
    { nil }
    func stop(name: String) async {}
    func restart(name: String) async -> Bool { true }
    func remove(name: String) async -> Bool { true }
    func isRunning(_ name: String) async -> Bool { false }
    func containerExists(_ name: String) async -> Bool { false }
    func list() async -> [String] { [] }
    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? { nil }
    func currentDownloadProgress() async -> WorkspaceDownloadProgress? { nil }
    func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe { .responsive }
    func resetNetwork() async {}
    func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
        WorkspaceExitDiagnosis(running: false, oomKills: nil, sample: nil)
    }
    func removeDefaultRootfs() async {}
    func prefetchDefaultImage() async {}
    func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus { .upToDate }
}
