#if os(Linux)
import Foundation
import Glibc
import HydrangeaProtocol
import HydrangeaWorkspaces
import HydrangeaWorkspacesLinux
import Testing

// OPT-0.7.5: `ensureRunning` clears its in-flight start entry inside the start itself (on the
// engine's actor, identity-checked), not in the first caller's `defer`. The intake found the old
// window narrow (an unstructured task is not cancelled with its caller); these tests pin the
// behaviour either way: a cancelled caller leaves no stale entry, concurrent callers share one
// start, and a start that ended is never handed to a later caller after the container stopped.

/// A runtime whose `start` waits at a gate the test opens; everything else is `FakeRuntime`'s.
final class GatedRuntime: HostKernelRuntime, @unchecked Sendable {
    let base: FakeRuntime
    private let lock = NSLock()
    private var closed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var entered = 0

    init(_ base: FakeRuntime) { self.base = base }

    var startsEntered: Int { lock.withLock { entered } }

    func close() { lock.withLock { closed = true } }
    func open() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            closed = false
            defer { waiters = [] }
            return waiters
        }
        for waiter in waiting { waiter.resume() }
    }

    func version() async -> String? { await base.version() }
    func create(id: String, bundle: String) async throws { try await base.create(id: id, bundle: bundle) }
    func start(id: String) async throws {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let wait = lock.withLock { () -> Bool in
                entered += 1
                if closed { waiters.append(continuation) }
                return closed
            }
            if !wait { continuation.resume() }
        }
        try await base.start(id: id)
    }
    func state(id: String) async -> HostKernelContainerState? { await base.state(id: id) }
    func kill(id: String, signal: Int32) async { await base.kill(id: id, signal: signal) }
    func delete(id: String) async { await base.delete(id: id) }
    func list() async -> [String] { await base.list() }
    func exec(
        id: String, process: String, cgroup: String?, pidFile: String, stdin: StdinMode
    ) throws -> any ProcessHandle {
        try base.exec(id: id, process: process, cgroup: cgroup, pidFile: pidFile, stdin: stdin)
    }
}

@Suite("Host-kernel engine: ensureRunning's in-flight entry (OPT-0.7.5)", .serialized,
    .timeLimit(.minutes(1)))
struct EnsureRunningCancelTests {
    private struct Rig {
        let host: FakeGateHost
        let state: ScratchDirectory
        let template: ScratchDirectory
        let worktree: ScratchDirectory
        let runtime: GatedRuntime
        let engine: HostKernelContainerEngine

        var starts: Int { runtime.base.log.all.filter { $0.hasPrefix("start ") }.count }

        func spec() -> ContainerSpec {
            ContainerSpec(
                name: "box1", image: "agent:1",
                mounts: [.init(host: worktree.path, container: worktree.path, readOnly: false)],
                workdir: worktree.path, env: [:], idleTimeout: 60, agentHomeStaging: "/s",
                agentHomeWritable: "/h", cpus: 2, memoryGiB: 3)
        }
    }

    private func rig() throws -> Rig {
        let host = try FakeGateHost()
        let state = try ScratchDirectory("state")
        let template = try ScratchDirectory("rootfs")
        let worktree = try ScratchDirectory("worktree")
        FileManager.default.createFile(atPath: template.path + "/marker", contents: Data("t".utf8))
        let fake = FakeRuntime()
        fake.cgroupParent = host.cgroupMount + "/workspaces"
        try host.makeCgroup("/workspaces")
        FileManager.default.createFile(
            atPath: host.cgroupMount + "/workspaces/cgroup.subtree_control",
            contents: Data("cpu memory pids".utf8))
        let runtime = GatedRuntime(fake)
        let engine = HostKernelContainerEngine(
            configuration: .init(
                stateRoot: state.path,
                cgroups: HostKernelCgroups(mount: host.cgroupMount, parent: "/workspaces/"),
                rootfs: HostKernelDirectoryRootfs(directories: ["agent:1": template.path]),
                runtime: runtime, defaultImage: "agent:1", gate: host.gate(),
                execGate: RecordingExecGate(log: fake.log), stopGrace: .milliseconds(50)))
        return Rig(host: host, state: state, template: template, worktree: worktree, runtime: runtime, engine: engine)
    }

    private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    @Test("A caller cancelled during the start leaves no stale entry: after a stop, the next call starts again")
    func cancelDuringStartLeavesNoStaleEntry() async throws {
        let rig = try rig()
        rig.runtime.close()
        let engine = rig.engine
        let spec = rig.spec()
        let caller = Task { try await engine.ensureRunning(spec) }
        #expect(await eventually { rig.runtime.startsEntered == 1 })
        caller.cancel()
        rig.runtime.open()
        let first = try await caller.value
        #expect(first.generation == 1)

        // The container stops behind the engine's back; the next call must start it again rather
        // than be handed the finished start.
        await rig.runtime.base.kill(id: "box1", signal: SIGKILL)
        let second = try await engine.ensureRunning(spec)
        #expect(rig.starts == 2)
        #expect(second.generation > first.generation)
        #expect(await engine.isRunning("box1"))
        await engine.stop(name: "box1")
    }

    @Test("Concurrent callers share one start, and the entry is gone once it ended")
    func concurrentCallersShareOneStart() async throws {
        let rig = try rig()
        rig.runtime.close()
        let engine = rig.engine
        let spec = rig.spec()
        let callers = (0..<4).map { _ in Task { try await engine.ensureRunning(spec) } }
        #expect(await eventually { rig.runtime.startsEntered == 1 })
        callers[1].cancel()
        rig.runtime.open()
        var results: [WorkspaceStarted] = []
        for caller in callers { results.append(try await caller.value) }
        #expect(Set(results.map(\.generation)).count == 1)
        #expect(rig.starts == 1)

        await rig.runtime.base.kill(id: "box1", signal: SIGKILL)
        _ = try await engine.ensureRunning(spec)
        #expect(rig.starts == 2, "a later call after the stop starts afresh")
        await engine.stop(name: "box1")
    }
}
#endif
