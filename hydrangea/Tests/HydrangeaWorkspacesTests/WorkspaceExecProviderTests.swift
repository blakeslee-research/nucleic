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

    // MARK: VM engine provider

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
}
