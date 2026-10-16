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

    @Test func limitsWithoutTheirControllerAreLeftOut() async throws {
        let f = try EngineFixture(controllers: "pids")
        _ = try await f.engine.ensureRunning(f.spec())
        let linux = try #require(try f.config()["linux"] as? [String: Any])
        let resources = try #require(linux["resources"] as? [String: Any])
        #expect(resources["memory"] == nil && resources["cpu"] == nil && resources["pids"] != nil)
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

    @Test func aMaintenanceExecIsNeverBound() async throws {
        let f = try EngineFixture()
        _ = try await f.engine.ensureRunning(f.spec())
        f.runtime.execOutput = ["one", "two"]
        f.runtime.execStatus = 3
        let result = await f.engine.runCapturing(
            name: "box1", argv: ["true"], env: [:], user: WorkspaceUser(uid: 0, gid: 0))
        #expect(result?.exitCode == 3)
        #expect(result?.output == "one\ntwo")
        #expect(!f.runtime.log.all.contains { $0.hasPrefix("bind ") })
        #expect(await f.engine.runCapturing(
            name: "nope", argv: ["true"], env: [:], user: WorkspaceUser(uid: 0, gid: 0)) == nil)
        await #expect(throws: HostKernelError.notRunning("nope")) {
            _ = try await f.engine.exec("nope", .maintenance(argv: ["true"]))
        }
    }

    @Test func stopRestartAndRemove() async throws {
        let f = try EngineFixture()
        _ = try await f.engine.ensureRunning(f.spec())
        let first = await f.engine.gateTransport(name: "box1")
        #expect(first?.generationID == "box1-1")

        await f.engine.stop(name: "box1")
        #expect(f.runtime.log.all.suffix(3) == ["kill box1 15", "delete box1", "gate-stopped box1"])
        #expect(await !f.engine.isRunning("box1"))
        #expect(await f.engine.containerExists("box1"))
        #expect(await f.engine.gateTransport(name: "box1") == nil)

        #expect(await f.engine.restart(name: "box1"))
        #expect(await f.engine.gateTransport(name: "box1")?.generationID == "box1-2")

        #expect(await f.engine.remove(name: "box1"))
        #expect(await !f.engine.containerExists("box1"))
        #expect(await !f.engine.restart(name: "box1"))
    }

    @Test func aFailedCreateLeavesNothingRunning() async throws {
        let f = try EngineFixture()
        f.runtime.failCreate = true
        await #expect(throws: HostKernelError.self) { _ = try await f.engine.ensureRunning(f.spec()) }
        #expect(f.runtime.log.all.last == "delete box1")
        #expect(await f.engine.list().isEmpty)
    }

    @Test func relayedSocketsAreBindMountedAtTheContractsPath() async throws {
        let contract = WorkspaceGuestContract(
            relayedSockets: [.init(name: "control", guestPath: "/run/x/control.sock", bridgePort: 9)],
            controlBridgeGuestPath: "/usr/local/bin/bridge", vmAgentPort: 1)
        let f = try EngineFixture(contract: contract)
        let socket = f.state.path + "/c.sock"
        await #expect(throws: HostKernelError.self) {
            _ = try await f.engine.ensureRunning(
                f.spec(sockets: [.init(name: "control", hostPath: socket)]))
        }
        FileManager.default.createFile(atPath: socket, contents: Data())
        await #expect(throws: HostKernelError.relayedSocket("the guest contract has no socket named proxy")) {
            _ = try await f.engine.ensureRunning(f.spec(sockets: [.init(name: "proxy", hostPath: socket)]))
        }
        _ = try await f.engine.ensureRunning(f.spec(sockets: [.init(name: "control", hostPath: socket)]))
        let mounts = try #require(try f.config()["mounts"] as? [[String: Any]])
        let mount = try #require(mounts.first { $0["destination"] as? String == "/run/x/control.sock" })
        #expect(mount["source"] as? String == socket)
        #expect(f.engine.controlChannelOrder == .bindBeforeStart)
        // The probe execs a socket test at the guest path.
        #expect(await f.engine.probeControlPlane(name: "box1") == .responsive)
        #expect(f.runtime.log.all.last?.contains("\"test\"") == true)
    }

    @Test func readoutsComeFromTheCgroupFiles() async throws {
        let f = try EngineFixture()
        _ = try await f.engine.ensureRunning(f.spec())
        let group = f.host.cgroupMount + "/workspaces/box1"
        try FileManager.default.createDirectory(atPath: group, withIntermediateDirectories: true)
        func put(_ file: String, _ text: String) {
            FileManager.default.createFile(atPath: group + "/" + file, contents: Data(text.utf8))
        }
        put("cpu.stat", "usage_usec 1000\nuser_usec 600\n")
        put("memory.current", "1048576\n")
        put("memory.max", "max\n")
        put("memory.events", "low 0\nhigh 0\nmax 2\noom 1\noom_kill 1\n")
        put("io.stat", "8:0 rbytes=100 wbytes=20 rios=1 wios=1\n8:16 rbytes=5 wbytes=0\n")
        let reading = try #require(f.cgroups.reading("box1"))
        #expect(reading == .init(
            cpuUsageMicros: 1000, memoryCurrentBytes: 1 << 20, memoryMaxBytes: nil, ioBytes: 125,
            oomKills: 1))
        let sample = try #require(await f.engine.sampleResourceUsage(name: "box1"))
        #expect(sample.memoryUsedBytes == 1 << 20)
        #expect(sample.memoryTotalBytes == 3 << 30)  // memory.max is "max": the spec's size
        #expect(sample.ioBytes == 125)
        #expect(sample.cpuPercent == 0)
        let diagnosis = await f.engine.diagnoseKill(name: "box1")
        #expect(diagnosis.running && diagnosis.oomKills == 1)
        #expect(diagnosis.sample == WorkspaceResourceSample(memoryUsedBytes: 1 << 20, memoryTotalBytes: 3 << 30))
        #expect(await f.engine.sampleResourceUsage(name: "nope") == nil)
    }

    @Test func theProfileOffersTheContainerClassesWithTheHostGate() async throws {
        let f = try EngineFixture()
        let profile = await f.engine.probe()
        #expect(Set(profile.offers.map(\.workspaceClass)) == [
            .sessionContainer, .controlContainer, .scratchContainer,
        ])
        #expect(profile.offers.allSatisfy {
            $0.engine == .linuxHostKernel && $0.coverage == .containerWithShell
                && $0.kernelGate == .available
        })
        f.runtime.installed = false
        let missing = await f.engine.probe()
        #expect(missing.offers.isEmpty)
        #expect(missing.unavailable[.sessionContainer]?.contains("install the crun package") == true)
    }

    @Test func diskGCKeepsWhatIsKeptOrRunning() async throws {
        let f = try EngineFixture()
        _ = try await f.engine.ensureRunning(f.spec(name: "live"))
        _ = try await f.engine.ensureRunning(f.spec(name: "kept"))
        _ = try await f.engine.ensureRunning(f.spec(name: "gone"))
        await f.engine.stop(name: "kept")
        await f.engine.stop(name: "gone")
        await f.engine.reconcileDisk(keep: WorkspaceKeepSet(names: ["kept"]))
        let left = try FileManager.default.contentsOfDirectory(atPath: f.state.path + "/containers").sorted()
        #expect(left == ["kept", "live"])
        #expect(await f.engine.checkDefaultImageUpdate() == .upToDate)
    }
}

final class PhaseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var phases: [WorkspaceExecPhase] = []
    func add(_ phase: WorkspaceExecPhase) { lock.withLock { phases.append(phase) } }
    var all: [WorkspaceExecPhase] { lock.withLock { phases } }
}

@Suite("Rung 2's gate probe and the ladder wiring")
struct HostKernelRungTests {
    func status(
        _ host: FakeLinuxHost, configured: String? = nil, cgroups: HostKernelCgroups? = nil,
        runtime: String? = nil
    ) -> LinuxHostGateStatus {
        HostKernelGateProbe(
            view: host, configuredWriter: configured, cgroups: cgroups, runtimeBinary: runtime
        ).probeGate(kernel: LinuxKernelIdentity(reading: host))
    }

    @Test func theConfiguredWriterIsComparedWithTheKernelsTrimmedValue() {
        // The cmdline carries trailing slashes; the kernel stored the trimmed path.
        let host = FakeLinuxHost.hydrangeaOSHost(writer: "/system.slice/hydrangead.service//")
        #expect(status(host, configured: "/system.slice/hydrangead.service").writerReady)
        #expect(status(host, configured: "/system.slice/hydrangead.service/").writerReady)
        #expect(
            status(host, configured: "/system.slice/other.service").blocker
                == "the kernel's hydrangeaos_gate.writer is /system.slice/hydrangead.service (as "
                + "trimmed at boot), but this daemon is configured for /system.slice/other.service")
        #expect(status(host, configured: "relative").blocker?.contains("not a value the kernel accepts") == true)
        // A kernel fact still comes first.
        let unset = FakeLinuxHost.hydrangeaOSHost(writer: nil)
        #expect(status(unset, configured: "/x").blocker?.contains("accepts only PID 1") == true)
    }

    @Test func workspaceCgroupsMustSitOutsideTheWriterSubtree() {
        let host = FakeLinuxHost.hydrangeaOSHost()
        let inside = HostKernelCgroups(parent: "/system.slice/hydrangead.service/workspaces")
        #expect(status(host, cgroups: inside).blocker?.contains("inside the writer cgroup") == true)
        // A prefix twin is outside (componentwise, as the kernel matches).
        let twin = HostKernelCgroups(parent: "/system.slice/hydrangead.service2")
        #expect(status(host, cgroups: twin).writerReady)
        #expect(status(host, cgroups: HostKernelCgroups(parent: "/workspaces.slice")).writerReady)
    }

    @Test func aMissingRuntimeBlocksTheRung() {
        let host = FakeLinuxHost.hydrangeaOSHost()
        #expect(status(host, runtime: "no-such-runtime-k2").blocker
            == "the OCI runtime no-such-runtime-k2 is not installed: install the crun package")
        #expect(status(host, runtime: "/bin/sh").writerReady)
    }

    @Test func theLadderTakesRungTwoWithTheHostKernelEngine() async throws {
        let f = try EngineFixture()
        let host = FakeLinuxHost.hydrangeaOSHost()
        let rung = HostKernelRung(
            configuration: f.engine.configuration, gate: f.gate, view: host,
            configuredWriter: "/system.slice/hydrangead.service", runtimeBinary: nil)
        let probe = LinuxHostProbe(view: host, hostKernel: rung)
        let report = probe.report()
        #expect(report.rung == .hostKernel)
        #expect(report.skipped[.microVM] != nil)
        let profile = await probe.profile()
        #expect(profile.offer(for: .sessionContainer)?.engine == .linuxHostKernel)
        #expect(profile.offer(for: .host) != nil)

        // The daemon's cgroup is not the writer's: rung 3, with the reason.
        let elsewhere = FakeLinuxHost.hydrangeaOSHost(cgroup: "/user.slice/session-1.scope")
        let fallback = LinuxHostProbe(
            view: elsewhere,
            hostKernel: HostKernelRung(
                configuration: f.engine.configuration, gate: f.gate, view: elsewhere,
                runtimeBinary: nil)
        ).report()
        #expect(fallback.rung == .shellOnly)
        #expect(fallback.skipped[.hostKernel]?.contains("is not /system.slice/hydrangead.service") == true)
    }
}
#endif
