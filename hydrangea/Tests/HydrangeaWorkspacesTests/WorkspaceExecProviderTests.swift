import Foundation
import HydrangeaProtocol
@testable import HydrangeaWorkspaces
import Testing

/// Records binds; `listening` decides what `isListening` answers.
private actor RecordingBinder: WorkspaceEndpointBinder {
    private(set) var binds: [(WorkspaceEndpointRef, WorkspaceControlChannel)] = []
    private(set) var notes: [String?] = []
    let served: Bool
    let listening: Bool

    init(served: Bool = true, listening: Bool = true) {
        self.served = served
        self.listening = listening
    }

    func serves(_ endpoint: WorkspaceEndpointRef) async -> Bool { served }

    func bind(_ endpoint: WorkspaceEndpointRef, to channel: WorkspaceControlChannel) async throws
        -> WorkspaceControlChannel
    {
        binds.append((endpoint, channel))
        if case .tcp(let host, 0) = channel { return .tcp(host: host, port: 4242) }
        return channel
    }

    func isListening(_ endpoint: WorkspaceEndpointRef, on channel: WorkspaceControlChannel) async
        -> Bool
    { listening }

    func noteHostShellSocket(_ endpoint: WorkspaceEndpointRef, path: String?) async {
        notes.append(path)
    }
}

/// A binder that relies on every default.
private struct DefaultBinder: WorkspaceEndpointBinder {
    func bind(_ endpoint: WorkspaceEndpointRef, to channel: WorkspaceControlChannel) async throws
        -> WorkspaceControlChannel
    { channel }
    func isListening(_ endpoint: WorkspaceEndpointRef, on channel: WorkspaceControlChannel) async
        -> Bool
    { true }
}

/// A provider that takes every default: counts holds, records release.
private actor CountingProvider: WorkspaceExecProvider {
    private(set) var held = 0
    private(set) var released = 0

    func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        kind: WorkspaceLease.Kind
    ) async throws -> WorkspaceLease {
        held += 1
        return WorkspaceLease(
            workspace: WorkspaceID(name: spec.logicalName ?? "host", workspaceClass: spec.workspaceClass),
            physicalName: spec.logicalName ?? "host", generation: 1, owner: owner,
            ownerGeneration: ownerGeneration, kind: kind, acquiredAt: Date(timeIntervalSince1970: 0))
    }

    func release(_ lease: WorkspaceLease) async {
        held -= 1
        released += 1
    }

    func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment?
    { nil }

    func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        ProviderInertHandle()
    }

    func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? { nil }
}

private struct ProviderInertHandle: ProcessHandle {
    var stdoutLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var stderrLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var processID: Int32 { 0 }
    func writeLine(_ data: Data) throws {}
    func closeStdin() {}
    func sendSignal(_ sig: Int32) {}
    func wait() async -> Int32 { 0 }
}

/// A VM engine whose registry snapshots a test drives.
private actor ScriptedVMEngine: VMWorkspaceEngine {
    nonisolated let kind: WorkspaceEngineKind = .linuxCloudHypervisor
    private(set) var execs: [(String, WorkspaceExec)] = []
    private var generation: UInt64 = 1
    private var entries: [VMEntry] = []
    private var continuation: AsyncStream<[VMEntry]>.Continuation?
    private var subscribers = 0

    func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
    func reconcileDisk(keep: WorkspaceKeepSet) async {}
    func reclaimMemoryNow() async {}
    func stopAllForRelocation() async {}

    func ensureRunning(_ spec: VMSpec) async throws -> WorkspaceStarted {
        WorkspaceStarted(name: "phys-\(spec.name)", hostGateway: nil, generation: generation)
    }

    func exec(_ name: String, _ exec: WorkspaceExec, longRunning: VMLongRunning?) async throws
        -> any ProcessHandle
    {
        execs.append((name, exec))
        return ProviderInertHandle()
    }

    func suspend(name: String) async throws {}
    func resume(name: String) async throws {}
    func stop(name: String) async {}
    func remove(name: String) async -> Bool { true }
    func runningVMs() async -> [VMEntry] { entries }

    func changes() async -> AsyncStream<[VMEntry]> {
        subscribers += 1
        let (stream, continuation) = AsyncStream<[VMEntry]>.makeStream()
        self.continuation = continuation
        return stream
    }

    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? {
        entries.contains { $0.name == name }
            ? WorkspaceUsageSample(cpuPercent: 5, memoryUsedBytes: 10, memoryTotalBytes: 20) : nil
    }

    func baseStatus(_ guestOS: WorkspaceGuestOS) async -> VMBaseStatus { .ready }

    func publish(_ snapshot: [VMEntry]) {
        entries = snapshot
        continuation?.yield(snapshot)
    }

    func restart() { generation += 1 }
    var subscriberCount: Int { subscribers }
    var isSubscribed: Bool { continuation != nil }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func raise() { lock.withLock { count += 1 } }
    var raised: Int { lock.withLock { count } }
}

@Suite("Workspace exec providers (C1 D5)")
struct WorkspaceExecProviderTests {
    private let session = SessionID(rawValue: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
    private let endpoint = WorkspaceEndpointRef(token: "lease-token")

    private func container(control: String? = "/tmp/ctl.sock") -> ContainerSpec {
        ContainerSpec(
            name: "box", image: "img", mounts: [], workdir: "/w", env: [:], idleTimeout: 60,
            agentHomeStaging: "/s", agentHomeWritable: "/h", role: .controlContainer,
            relayedSockets: control.map {
                [ContainerSpec.RelayedSocket(name: WorkspaceGuestContract.controlSocketName, hostPath: $0)]
            } ?? [])
    }

    private let vm = VMSpec(
        name: "guest", guestOS: .linux, cpus: 2, memoryGiB: 4, idleTimeout: 60, guestUser: "agent")

    @Test("the control plane binds the relayed control socket and checks it listens")
    func bindsRelayedSocket() async throws {
        let binder = RecordingBinder()
        let binding = WorkspaceEndpointBinding(binder: binder, endpoint: endpoint)
        let path = try await WorkspaceControlPlane.bindAfterStart(.container(container()), endpoint: binding)
        #expect(path == "/tmp/ctl.sock")
        let binds = await binder.binds
        #expect(binds.count == 1)
        #expect(binds.first?.0 == endpoint)
        #expect(binds.first?.1 == .unixSocket(hostPath: "/tmp/ctl.sock"))
    }

    @Test("nothing to bind: no endpoint, an unserved endpoint, or a host workspace")
    func nothingToBind() async throws {
        #expect(try await WorkspaceControlPlane.bindAfterStart(.container(container()), endpoint: nil) == nil)
        let unserved = RecordingBinder(served: false)
        #expect(
            try await WorkspaceControlPlane.bindAfterStart(
                .container(container()),
                endpoint: WorkspaceEndpointBinding(binder: unserved, endpoint: endpoint)) == nil)
        #expect(await unserved.binds.isEmpty)
        #expect(
            try await WorkspaceControlPlane.bindAfterStart(
                .host, endpoint: WorkspaceEndpointBinding(binder: RecordingBinder(), endpoint: endpoint))
                == nil)
    }

    @Test("the control plane fails loudly: no socket, not listening, or a VM")
    func loudFailures() async {
        let binding = WorkspaceEndpointBinding(binder: RecordingBinder(), endpoint: endpoint)
        await #expect(throws: WorkspaceExecError.noControlSocket(workspace: "box")) {
            try await WorkspaceControlPlane.bindAfterStart(.container(container(control: nil)), endpoint: binding)
        }
        let deaf = WorkspaceEndpointBinding(binder: RecordingBinder(listening: false), endpoint: endpoint)
        await #expect(throws: WorkspaceExecError.notListening(path: "/tmp/ctl.sock")) {
            try await WorkspaceControlPlane.bindAfterStart(.container(container()), endpoint: deaf)
        }
        await #expect(throws: WorkspaceExecError.noControlChannel(.linuxVM)) {
            try await WorkspaceControlPlane.bindAfterStart(.vm(vm), endpoint: binding)
        }
    }

    @Test("binder defaults serve every endpoint and note nothing")
    func binderDefaults() async throws {
        let binder = DefaultBinder()
        #expect(await binder.serves(endpoint))
        await binder.noteHostShellSocket(endpoint, path: "/x")
        let binding = WorkspaceEndpointBinding(binder: binder, endpoint: endpoint)
        #expect(await binding.isServed())
        #expect(try await binding.bind(to: .tcp(host: "10.0.0.1", port: 0)) == .tcp(host: "10.0.0.1", port: 0))
    }

    @Test("the default endpoint-taking acquire binds after start and releases on a failed bind")
    func defaultAcquire() async throws {
        let provider = CountingProvider()
        let binding = WorkspaceEndpointBinding(binder: RecordingBinder(), endpoint: endpoint)
        let acquired = try await provider.acquire(
            .container(container()), for: session, ownerGeneration: 4, endpoint: binding)
        #expect(acquired.hostShellSocketPath == "/tmp/ctl.sock")
        #expect(acquired.lease.owner == session)
        #expect(acquired.lease.ownerGeneration == 4)
        #expect(acquired.lease.kind == .run)
        #expect(acquired.lease.workspace == WorkspaceID(name: "box", workspaceClass: .controlContainer))
        #expect(await provider.held == 1)

        let deaf = WorkspaceEndpointBinding(binder: RecordingBinder(listening: false), endpoint: endpoint)
        await #expect(throws: WorkspaceExecError.self) {
            _ = try await provider.acquire(
                .container(container()), for: session, ownerGeneration: nil, endpoint: deaf)
        }
        #expect(await provider.held == 1)
        #expect(await provider.released == 1)
        await provider.detach(WorkspaceRunAttachment(id: "none"))
    }

    @Test("a spec's class is the host, the container's role, or the guest's class")
    func specClass() {
        #expect(WorkspaceSpec.host.workspaceClass == .host)
        #expect(WorkspaceSpec.container(container()).workspaceClass == .controlContainer)
        #expect(WorkspaceSpec.vm(vm).workspaceClass == .linuxVM)
    }

    @Test("errors read as the host service that is missing")
    func errorWording() {
        #expect(WorkspaceExecError.noProvider(.sessionContainer).description
            == "no sandbox container service on this host")
        #expect(WorkspaceExecError.noProvider(.macOSVM).description == "no macOS VM service on this host")
        #expect(WorkspaceExecError.noControlSocket(workspace: "x").description
            == "containerized run has no control socket — the vsock control plane is mandatory")
        #expect(WorkspaceExecError.notListening(path: "/p").description
            == "approval control socket /p is not listening (control endpoint unreachable)")
    }

    // MARK: VM engine provider

    @Test("a VM lease holds the guest under the engine's name and generation")
    func vmLease() async throws {
        let engine = ScriptedVMEngine()
        let provider = VMEngineExecProvider(engine: engine, clock: { Date(timeIntervalSince1970: 9) })
        let lease = try await provider.acquire(.vm(vm), for: session, ownerGeneration: nil)
        #expect(lease.workspace == WorkspaceID(name: "guest", workspaceClass: .linuxVM))
        #expect(lease.physicalName == "phys-guest")
        #expect(lease.generation == 1)
        #expect(lease.acquiredAt == Date(timeIntervalSince1970: 9))
        #expect(await provider.holdCount("guest") == 1)

        let exec = WorkspaceExec(
            argv: ["uname"], workdir: "", attribution: WorkspaceExecAttribution(sessionID: session))
        _ = try await provider.exec(exec, in: lease)
        let execs = await engine.execs
        #expect(execs.map(\.0) == ["phys-guest"])
        #expect(execs.first?.1.attribution?.sessionID == session)

        await provider.release(lease)
        await provider.release(lease)
        #expect(await provider.holdCount("guest") == 0)
        await #expect(throws: WorkspaceExecError.unknownLease) {
            _ = try await provider.exec(exec, in: lease)
        }
    }

    @Test("a VM provider serves only VM specs")
    func vmUnsupported() async {
        let provider = VMEngineExecProvider(engine: ScriptedVMEngine())
        await #expect(throws: WorkspaceExecError.unsupportedSpec(.controlContainer)) {
            _ = try await provider.acquire(.container(container()), for: session, ownerGeneration: nil)
        }
    }

    @Test("an attached run hears its guest stop, once; a detached run does not")
    func vmLoss() async throws {
        let engine = ScriptedVMEngine()
        let provider = VMEngineExecProvider(engine: engine)
        let lease = try await provider.acquire(.vm(vm), for: session, ownerGeneration: nil)
        let lost = Flag()
        let detachedLost = Flag()
        let attachment = try #require(await provider.attach(lease) { lost.raise() })
        #expect(attachment.leaseID == lease.id)
        let other = try #require(await provider.attach(lease) { detachedLost.raise() })
        await provider.detach(other)
        for _ in 0..<2_000 where !(await engine.isSubscribed) { await Task.yield() }

        // A snapshot that predates the boot settles nothing; one that shows the guest live arms it.
        await provider.observe([])
        #expect(lost.raised == 0)
        await provider.observe([VMEntry(name: "phys-guest", guestOS: .linux, state: .running)])
        await provider.observe([VMEntry(name: "phys-guest", guestOS: .linux, state: .suspended)])
        #expect(lost.raised == 0)
        await provider.observe([])
        #expect(lost.raised == 1)
        await provider.observe([VMEntry(name: "phys-guest", guestOS: .linux, state: .stopped)])
        #expect(lost.raised == 1)
        #expect(detachedLost.raised == 0)
        #expect(await engine.subscriberCount == 1)
    }

    @Test("an explicit stop settles the run through the engine's change stream")
    func vmStopThroughStream() async throws {
        let engine = ScriptedVMEngine()
        let provider = VMEngineExecProvider(engine: engine)
        let lease = try await provider.acquire(.vm(vm), for: session, ownerGeneration: nil)
        let lost = Flag()
        _ = try #require(await provider.attach(lease) { lost.raise() })
        for _ in 0..<2_000 where !(await engine.isSubscribed) { await Task.yield() }
        await engine.publish([VMEntry(name: "phys-guest", guestOS: .linux, state: .stopped)])
        for _ in 0..<2_000 where lost.raised == 0 { await Task.yield() }
        #expect(lost.raised == 1)
    }

    @Test("a stale or released lease cannot attach")
    func vmStaleAttach() async throws {
        let engine = ScriptedVMEngine()
        let provider = VMEngineExecProvider(engine: engine)
        let stale = try await provider.acquire(.vm(vm), for: session, ownerGeneration: nil)
        await engine.restart()
        _ = try await provider.acquire(.vm(vm), for: session, ownerGeneration: nil)
        #expect(await provider.attach(stale, onLost: {}) == nil)
        let current = try await provider.acquire(.vm(vm), for: session, ownerGeneration: nil)
        await provider.release(current)
        #expect(await provider.attach(current, onLost: {}) == nil)
    }

    @Test("the VM post-mortem reports the guest's state and memory")
    func vmDiagnosis() async throws {
        let engine = ScriptedVMEngine()
        let provider = VMEngineExecProvider(engine: engine)
        _ = try await provider.acquire(.vm(vm), for: session, ownerGeneration: nil)
        let id = WorkspaceID(name: "guest", workspaceClass: .linuxVM)
        #expect(await provider.diagnoseExit(of: id)
            == WorkspaceExitDiagnosis(running: false, oomKills: nil, sample: nil))
        await engine.publish([VMEntry(name: "phys-guest", guestOS: .linux, state: .running)])
        #expect(await provider.diagnoseExit(of: id)
            == WorkspaceExitDiagnosis(
                running: true, oomKills: nil,
                sample: WorkspaceResourceSample(memoryUsedBytes: 10, memoryTotalBytes: 20)))
        #expect(await provider.diagnoseExit(
            of: WorkspaceID(name: "box", workspaceClass: .sessionContainer)) == nil)
    }
}
