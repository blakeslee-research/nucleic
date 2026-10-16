#if os(Linux)
import Foundation
import Glibc
import HydrangeaProtocol
import HydrangeaWorkspaces
import HydrangeaWorkspacesLinux
import Testing

/// Whether this machine can run real containers: root, `crun` installed, a static `busybox` for the
/// rootfs, and a writable cgroup2 mount. A scratch box with crun installed qualifies; a developer
/// laptop usually does not, and the suite is skipped there.
enum RealCrun {
    static let busybox = (["/bin/busybox", "/usr/bin/busybox"] as [String]).first {
        access($0, X_OK) == 0
    }

    static var available: Bool {
        let crun = (["/usr/bin/crun", "/usr/local/bin/crun", "/usr/sbin/crun"] as [String]).contains {
            access($0, X_OK) == 0
        }
        guard geteuid() == 0, busybox != nil, crun else { return false }
        let probe = "/sys/fs/cgroup/k2-probe-\(getpid())"
        guard mkdir(probe, 0o755) == 0 else { return false }
        rmdir(probe)
        return true
    }
}

@Suite("The host-kernel engine under real crun", .enabled(if: RealCrun.available), .serialized)
struct HostKernelCrunTests {
    let a = SessionID(rawValue: "AAAAAAAA-1111-0000-0000-000000000001")

    @Test func createStartExecStopRemoveWithTheIdenticalPathWorktree() async throws {
        let state = try ScratchDirectory("crun-state")
        let template = try ScratchDirectory("crun-rootfs")
        let worktree = try ScratchDirectory("crun-worktree")
        chmod(worktree.path, 0o777)
        let busybox = try #require(RealCrun.busybox)
        try FileManager.default.createDirectory(atPath: template.path + "/bin", withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: busybox, toPath: template.path + "/bin/busybox")
        for applet in ["sh", "cat", "id", "sleep", "echo", "test", "ls"] {
            try FileManager.default.createSymbolicLink(
                atPath: template.path + "/bin/" + applet, withDestinationPath: "busybox")
        }
        // A fake securityfs for the gate (this kernel has none), over the real cgroup mount, so
        // the subjects the engine registers are the real exec cgroups' ids.
        let nodes = try FakeGateHost()
        let gate = HostKernelGate(directory: nodes.nodes, cgroupMount: "/sys/fs/cgroup")
        let parent = "/k2-test-\(getpid())"
        let coordinator = HydrangeaGateCoordinator(
            scratchNamePrefix: "scratch-", lockDebounce: .milliseconds(1), mode: { .observe })
        await coordinator.install(
            HydrangeaGateProviders(
                lockState: { [] },
                session: { [a, worktree] id in
                    HydrangeaGateSessionInfo(
                        sessionID: id, lockIdentity: a, worktree: worktree.path, gitDir: nil,
                        domain: "d")
                },
                scratchOwner: { _ in nil }))
        let engine = HostKernelContainerEngine(
            configuration: .init(
                stateRoot: state.path,
                cgroups: HostKernelCgroups(parent: parent),
                rootfs: HostKernelDirectoryRootfs(directories: ["busybox": template.path]),
                defaultImage: "busybox", gate: gate, execGate: coordinator,
                stopGrace: .milliseconds(500)))
        defer { rmdir("/sys/fs/cgroup" + parent) }

        let spec = ContainerSpec(
            name: "k2real", image: "busybox",
            mounts: [.init(host: worktree.path, container: worktree.path, readOnly: false)],
            workdir: worktree.path, env: [:], idleTimeout: 60, agentHomeStaging: "/s",
            agentHomeWritable: "/h", cpus: 1, memoryGiB: 1)
        let started = try await engine.ensureRunning(spec)
        #expect(started.generation == 1)
        #expect(await engine.isRunning("k2real"))
        #expect(await engine.list() == ["k2real"])
        await HydrangeaGateEngineAttachment(coordinator: coordinator, engine: engine)
            .containerStarted(spec, physicalName: "k2real")

        // A session exec as an unprivileged user, in its own cgroup, writing through the
        // identical-path mount.
        let handle = try await engine.exec(
            "k2real",
            WorkspaceExec(
                argv: ["/bin/sh", "-c", "cat /proc/self/cgroup; id -u; echo hi > out.txt; sleep 1"],
                workdir: worktree.path, user: WorkspaceUser(uid: 1000, gid: 1000), stdin: .closed,
                attribution: .init(sessionID: a)))
        try await Task.sleep(for: .milliseconds(400))
        let registered = gate.registeredSubjects().filter { $0.container == "k2real" && $0.execID != "" }
        #expect(registered.count == 1)
        if let entry = registered.first {
            var info = stat()
            stat("/sys/fs/cgroup\(parent)/k2real/\(entry.execID)", &info)
            #expect(entry.cgroupID == UInt64(info.st_ino))
            #expect(entry.subjectID == HydrangeaGateSubject.id(for: a))
        }
        var lines: [String] = []
        for try await line in handle.stdoutLines { lines.append(String(decoding: line, as: UTF8.self)) }
        #expect(await handle.wait() == 0)
        #expect(lines.count == 2)
        #expect(lines.first?.hasPrefix("0::/exec-") == true)
        #expect(lines.last == "1000")
        #expect(handle.supportsHostCPUSampling)
        #expect(
            (try? String(contentsOfFile: worktree.path + "/out.txt", encoding: .utf8)) == "hi\n")
        #expect(await coordinator.status(container: "k2real") == .active(mode: "observe", subjects: 1))

        // Maintenance capture, readouts, the control-plane probe without a socket.
        let captured = await engine.runCapturing(
            name: "k2real", argv: ["/bin/sh", "-c", "echo out; echo err >&2; exit 4"], env: [:],
            user: WorkspaceUser(uid: 0, gid: 0))
        #expect(captured?.exitCode == 4)
        #expect(captured?.output.split(separator: "\n").sorted() == ["err", "out"])
        #expect(await engine.sampleResourceUsage(name: "k2real") != nil)
        #expect(await engine.diagnoseKill(name: "k2real").running)

        await engine.stop(name: "k2real")
        #expect(await !engine.isRunning("k2real"))
        #expect(access("/sys/fs/cgroup\(parent)/k2real", F_OK) != 0)
        #expect(gate.registeredSubjects().isEmpty)
        #expect(await engine.restart(name: "k2real"))
        #expect(await engine.isRunning("k2real"))
        #expect(await engine.remove(name: "k2real"))
        #expect(await engine.list().isEmpty)
    }
}
#endif
