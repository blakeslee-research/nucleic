#if os(Linux)
import Foundation
import Glibc
import HydrangeaProtocol
import HydrangeaWorkspaces
import HydrangeaWorkspacesLinux
import Testing

/// An engine over a fake runtime, a fake cgroup mount, a fake securityfs and a directory rootfs.
struct EngineFixture {
    let host: FakeGateHost
    let state: ScratchDirectory
    let template: ScratchDirectory
    let worktree: ScratchDirectory
    let runtime: FakeRuntime
    let gate: HostKernelGate
    let engine: HostKernelContainerEngine
    let cgroups: HostKernelCgroups

    init(contract: WorkspaceGuestContract? = nil, controllers: String = "cpu memory pids") throws {
        host = try FakeGateHost()
        state = try ScratchDirectory("state")
        template = try ScratchDirectory("rootfs")
        worktree = try ScratchDirectory("worktree")
        FileManager.default.createFile(atPath: template.path + "/marker", contents: Data("t".utf8))
        runtime = FakeRuntime()
        runtime.cgroupParent = host.cgroupMount + "/workspaces"
        gate = host.gate()
        cgroups = HostKernelCgroups(mount: host.cgroupMount, parent: "/workspaces/")
        try host.makeCgroup("/workspaces")
        FileManager.default.createFile(
            atPath: host.cgroupMount + "/workspaces/cgroup.subtree_control",
            contents: Data(controllers.utf8))
        engine = HostKernelContainerEngine(
            configuration: .init(
                stateRoot: state.path, cgroups: cgroups,
                rootfs: HostKernelDirectoryRootfs(directories: ["agent:1": template.path]),
                runtime: runtime, defaultImage: "agent:1", guestContract: contract, gate: gate,
                execGate: RecordingExecGate(log: runtime.log), stopGrace: .milliseconds(50)))
    }

    func spec(name: String = "box1", sockets: [ContainerSpec.RelayedSocket] = []) -> ContainerSpec {
        ContainerSpec(
            name: name, image: "agent:1",
            mounts: [
                .init(host: worktree.path, container: worktree.path, readOnly: false),
                .init(host: "/etc/hosts", container: "/mnt/hosts", readOnly: true),
            ],
            workdir: worktree.path, env: [:], idleTimeout: 60, agentHomeStaging: "/s",
            agentHomeWritable: "/h", cpus: 2, memoryGiB: 3, relayedSockets: sockets)
    }

    func config(_ name: String = "box1") throws -> [String: Any] {
        let data = try Data(contentsOf: URL(fileURLWithPath: state.path + "/containers/\(name)/config.json"))
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

@Suite("The host-kernel container engine over a fake runtime")
struct HostKernelEngineTests {
    let a = SessionID(rawValue: "AAAAAAAA-1111-0000-0000-000000000001")

    @Test func ensureRunningWritesABundleWithTheIdenticalPathWorktreeMount() async throws {
        let f = try EngineFixture()
        let started = try await f.engine.ensureRunning(f.spec())
        #expect(started == WorkspaceStarted(name: "box1", hostGateway: nil, generation: 1))
        #expect(f.runtime.log.all == [
            "create box1 \(f.state.path)/containers/box1", "start box1",
        ])
        // The rootfs is a clone of the template, not the template itself.
        let rootfs = f.state.path + "/containers/box1/rootfs"
        #expect(FileManager.default.fileExists(atPath: rootfs + "/marker"))

        let config = try f.config()
        #expect((config["root"] as? [String: Any])?["path"] as? String == rootfs)
        let mounts = try #require(config["mounts"] as? [[String: Any]])
        let worktree = try #require(mounts.first { $0["destination"] as? String == f.worktree.path })
        #expect(worktree["source"] as? String == f.worktree.path)
        #expect(worktree["options"] as? [String] == ["rbind", "rw"])
        let hosts = try #require(mounts.first { $0["destination"] as? String == "/mnt/hosts" })
        #expect(hosts["options"] as? [String] == ["rbind", "ro"])
        #expect(mounts.contains { $0["destination"] as? String == "/etc/resolv.conf" })

        let linux = try #require(config["linux"] as? [String: Any])
        #expect(linux["cgroupsPath"] as? String == "/workspaces/box1")
        let namespaces = (linux["namespaces"] as? [[String: Any]])?.compactMap { $0["type"] as? String }
        #expect(namespaces == ["pid", "ipc", "uts", "mount", "cgroup"])
        let resources = try #require(linux["resources"] as? [String: Any])
        #expect((resources["memory"] as? [String: Any])?["limit"] as? Int == 3 << 30)
        #expect((resources["cpu"] as? [String: Any])?["quota"] as? Int == 200_000)
        let process = try #require(config["process"] as? [String: Any])
        #expect(process["args"] as? [String] == ["sleep", "infinity"])
        let caps = (process["capabilities"] as? [String: Any])?["effective"] as? [String]
        #expect(caps?.contains("CAP_MAC_ADMIN") == false)
        #expect(caps?.contains("CAP_SYS_ADMIN") == false)

        // Idempotent: the same spec while running starts nothing.
        let again = try await f.engine.ensureRunning(f.spec())
        #expect(again.generation == 1)
        #expect(f.runtime.log.all.count == 2)
        #expect(await f.engine.isRunning("box1"))
        #expect(await f.engine.list() == ["box1"])
    }

    @Test func anExecGetsItsOwnCgroupBoundBeforeTheRuntimeRunsIt() async throws {
        let f = try EngineFixture()
        _ = try await f.engine.ensureRunning(f.spec())
        _ = try f.gate.apply(container: "box1", plan: HydrangeaGatePlan(mode: .observe))
        let phases = PhaseBox()
        let exec = WorkspaceExec(
            argv: ["node", "agent.js"], env: ["K": "v"], workdir: f.worktree.path,
            user: WorkspaceUser(uid: 501, gid: 20), attribution: .init(sessionID: a),
            onPhase: { phase in phases.add(phase) })
        let handle = try await f.engine.exec("box1", exec)
        #expect(await handle.wait() == 0)

        let log = f.runtime.log.all
        let bind = try #require(log.firstIndex { $0.hasPrefix("bind box1 exec-") })
        let run = try #require(log.firstIndex { $0.hasPrefix("exec box1 cgroup=exec-") })
        #expect(bind < run)
        let execID = String(log[bind].split(separator: " ")[2])
        #expect(log[run].contains("cgroup=\(execID) "))
        #expect(log[bind].hasSuffix(a.rawValue))
        #expect(phases.all == [.reserving, .dialing, .starting, .started])

        // The typed exec, as the runtime received it.
        let json = String(log[run].split(separator: " ", maxSplits: 3)[3].dropFirst("process=".count))
        let process = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(process["args"] as? [String] == ["node", "agent.js"])
        #expect(process["cwd"] as? String == f.worktree.path)
        #expect((process["user"] as? [String: Any])?["uid"] as? Int == 501)
        #expect((process["env"] as? [String])?.contains("K=v") == true)
        #expect((process["env"] as? [String])?.contains { $0.hasPrefix("PATH=") } == true)
        #expect(((process["capabilities"] as? [String: Any])?["effective"] as? [String]) == [])
        #expect(process["noNewPrivileges"] as? Bool == true)

        // The cgroup was made under the container's, and registered with the host gate.
        #expect(f.gate.registeredSubjects().isEmpty)  // no binding pushed for it in this test
        try await Task.sleep(for: .milliseconds(100))
        // Exited: the exec's files and cgroup are cleaned up.
        #expect(!FileManager.default.fileExists(
            atPath: f.host.cgroupMount + "/workspaces/box1/\(execID)"))
        #expect(
            (try? FileManager.default.contentsOfDirectory(
                atPath: f.state.path + "/containers/box1/execs"))?.isEmpty == true)
    }

}

final class PhaseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var phases: [WorkspaceExecPhase] = []
    func add(_ phase: WorkspaceExecPhase) { lock.withLock { phases.append(phase) } }
    var all: [WorkspaceExecPhase] { lock.withLock { phases } }
}
#endif
