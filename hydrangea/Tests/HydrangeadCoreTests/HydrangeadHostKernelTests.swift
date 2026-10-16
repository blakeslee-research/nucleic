import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import HydrangeadControl
import Testing

@testable import HydrangeadCore

@Suite struct HydrangeadWorkspacesConfigurationTests {
    @Test("the rung's knobs and the unavailable cap default and read from the file")
    func readsAndDefaults() throws {
        let minimal = try JSONDecoder().decode(
            HydrangeadConfiguration.self, from: Data(#"{"version":1}"#.utf8))
        #expect(minimal.workspaces == HydrangeadConfiguration.Workspaces())
        #expect(minimal.workspaces.cgroupParent == "/hydrangea.workspaces")
        #expect(minimal.workspaces.writerCgroup == nil)
        #expect(minimal.workspaces.runtime == "crun")
        #expect(minimal.workspaces.network == "host")
        #expect(minimal.workspaces.controlSocketGuestPath == "/run/hydrangea/control.sock")
        #expect(minimal.workspaces.controlBridgePort == 9099)
        #expect(minimal.workspaces.hostRoot == "/")
        #expect(minimal.sessions.maxUnavailable == 32)
        #expect(minimal.workspacesStateRoot == "/var/lib/hydrangead/workspaces")

        let full = try JSONDecoder().decode(
            HydrangeadConfiguration.self,
            from: Data(
                """
                {"version":1,"stateDirectory":"/srv/state",
                 "sessions":{"maxUnavailable":5},
                 "workspaces":{"cgroupParent":"/ws","writerCgroup":"/system.slice/h.service",
                  "cgroupMount":"/cg","runtime":"/usr/bin/crun","image":"img",
                  "rootfsDirectories":{"img":"/srv/rootfs"},"imageLayouts":{"o":"/srv/oci"},
                  "network":"none","controlSocketGuestPath":"/run/x.sock","controlBridgePort":7,
                  "hostRoot":"/fake"}}
                """.utf8))
        let workspaces = full.workspaces
        #expect(full.sessions.maxUnavailable == 5)
        #expect(workspaces.cgroupParent == "/ws")
        #expect(workspaces.writerCgroup == "/system.slice/h.service")
        #expect(workspaces.cgroupMount == "/cg")
        #expect(workspaces.runtime == "/usr/bin/crun")
        #expect(workspaces.image == "img")
        #expect(workspaces.rootfsDirectories == ["img": "/srv/rootfs"])
        #expect(workspaces.imageLayouts == ["o": "/srv/oci"])
        #expect(workspaces.network == "none")
        #expect(workspaces.controlSocketGuestPath == "/run/x.sock")
        #expect(workspaces.controlBridgePort == 7)
        #expect(workspaces.hostRoot == "/fake")
        #expect(full.workspacesStateRoot == "/srv/state/workspaces")
        let again = try JSONDecoder().decode(
            HydrangeadConfiguration.self, from: try JSONEncoder().encode(full))
        #expect(again == full)
    }

    @Test("a relative cgroup, a bad network, a negative cap and an empty image are refused")
    func refusals() {
        for (json, field) in [
            (#"{"workspaces":{"cgroupParent":"relative"}}"#, "workspaces.cgroupParent"),
            (#"{"workspaces":{"cgroupParent":"/"}}"#, "workspaces.cgroupParent"),
            (#"{"workspaces":{"writerCgroup":"x"}}"#, "workspaces.writerCgroup"),
            (#"{"workspaces":{"network":"bridge"}}"#, "workspaces.network"),
            (#"{"sessions":{"maxUnavailable":-1}}"#, "sessions.maxUnavailable"),
            (#"{"workspaces":{"controlBridgePort":0}}"#, "workspaces"),
            (#"{"workspaces":{"image":""}}"#, "workspaces"),
        ] {
            let text = json.dropLast() + #","version":1}"#
            do {
                _ = try JSONDecoder().decode(HydrangeadConfiguration.self, from: Data(text.utf8))
                Issue.record("accepted \(json)")
            } catch let error as HydrangeadConfigurationError {
                #expect(error == .invalid(field, error.invalidValue ?? ""), Comment(rawValue: json))
            } catch {
                Issue.record("\(json): \(error)")
            }
        }
    }
}

extension HydrangeadConfigurationError {
    /// The value an `invalid` error carries.
    var invalidValue: String? {
        if case .invalid(_, let value) = self { return value }
        return nil
    }
}

#if os(Linux)
import Glibc
import HydrangeaWorkspacesLinux

/// A directory tree standing in for the host's procfs, sysfs and securityfs, read through
/// `workspaces.hostRoot`: the probe's rung-2 path with the facts a hydrangeaOS host reports.
struct FakeHostRoot {
    let root: String

    static let service = "/system.slice/hydrangead.service"
    /// `CapEff` with every capability through 40.
    static let allCapabilities = "000001ffffffffff"
    /// The same with `CAP_MAC_ADMIN` (33) cleared.
    static let withoutMACAdmin = "000001fdffffffff"

    init(
        writer: String? = FakeHostRoot.service, cgroup: String = FakeHostRoot.service, uid: Int = 0,
        capabilities: String = FakeHostRoot.allCapabilities, gate: Bool = true
    ) throws {
        root = "/tmp/hydroot-\(UUID().uuidString.prefix(8).lowercased())"
        func write(_ path: String, _ text: String) throws {
            let full = root + path
            try FileManager.default.createDirectory(
                atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try text.write(toFile: full, atomically: false, encoding: .utf8)
        }
        try write("/proc/sys/kernel/osrelease", "6.18.15-hydrangeaos26.07\n")
        try write(
            "/proc/cmdline",
            "console=ttyS0 lockdown=integrity root=/dev/vda ro"
                + (writer.map { " hydrangeaos_gate.writer=\($0)" } ?? "") + "\n")
        try write("/proc/self/cgroup", "0::\(cgroup)\n")
        try write("/proc/self/status", "Name:\thydrangead\nUid:\t\(uid)\t\(uid)\t\(uid)\t\(uid)\nCapEff:\t\(capabilities)\n")
        try write("/proc/self/uid_map", "         0          0 4294967295\n")
        try write("/sys/kernel/security/lsm", "lockdown,capability" + (gate ? ",hydrangeaos_gate" : ""))
        if gate {
            try write("/sys/kernel/security/hydrangeaos_gate/mode", "observe\n")
            for node in ["rules", "subjects", "roots", "events"] {
                try write("/sys/kernel/security/hydrangeaos_gate/\(node)", "")
            }
        }
    }

    func remove() { try? FileManager.default.removeItem(atPath: root) }

    /// A configuration for the daemon reading this tree, with `/bin/sh` as the "runtime" so the
    /// probe's presence check needs no crun on the machine running the tests.
    func configuration(
        under base: String, writerCgroup: String? = FakeHostRoot.service,
        cgroupParent: String = "/hydd-workspaces", runtime: String = "/bin/sh"
    ) -> HydrangeadConfiguration {
        var configuration = HydrangeadConfiguration(
            hostName: "test-host", stateDirectory: base + "/state", runtimeDirectory: base + "/run",
            naming: .init(prefix: "hydtest"))
        configuration.workspaces.hostRoot = root
        configuration.workspaces.writerCgroup = writerCgroup
        configuration.workspaces.cgroupParent = cgroupParent
        configuration.workspaces.runtime = runtime
        return configuration
    }
}

@Suite(.serialized) struct HydrangeadHostKernelRungTests {
    static func probe(
        _ host: FakeHostRoot, _ configure: (inout HydrangeadConfiguration) -> Void = { _ in }
    ) async -> HydrangeadCheckReport {
        var configuration = host.configuration(under: "/tmp/hyd-unused")
        configure(&configuration)
        return await HydrangeadCheckReport.probe(configuration: configuration, path: nil)
    }

    @Test("a hydrangeaOS host whose kernel, writer, cgroup and runtime line up takes rung 2")
    func rungTwo() async throws {
        let host = try FakeHostRoot()
        defer { host.remove() }
        let report = await Self.probe(host)
        #expect(report.ladder.chosen == "hostKernel")
        #expect(report.onHostKernelRung)
        #expect(report.hostKernelBlocker == nil)
        #expect(report.ladder.hydrangeaOSKernel)
        #expect(report.ladder.gate.contains("present (mode observe)"))
        #expect(report.ladder.gate.contains("writer cgroup /system.slice/hydrangead.service"))
        #expect(report.profile.offers.map(\.workspaceClass).contains(.host))
        let text = report.rendered()
        #expect(text.contains("rung 1 microVM: skipped: no /dev/kvm"))
        #expect(text.contains("rung 2 hostKernel: CHOSEN"))
        #expect(text.contains("rung 3 shellOnly: skipped: not reached"))
        #expect(text.contains("launchers: host, container (host-kernel engine)"))
        #expect(text.contains("host kernel rung"))
        #expect(text.contains("cgroups /sys/fs/cgroup/hydd-workspaces, writer cgroup /system.slice/hydrangead.service"))
        #expect(text.contains("IN USE"))
        #expect(text.contains("(the host kernel's gate)"))
    }

    @Test("the kernel's rules node is the last word: a node the daemon cannot open keeps it on rung 3")
    func kernelVerdict() async throws {
        let host = try FakeHostRoot()
        defer { host.remove() }
        chmod(host.root + "/sys/kernel/security/hydrangeaos_gate/rules", 0)
        // Root opens anything; a non-root test run proves the verdict path instead.
        let report = await Self.probe(host)
        #expect(report.ladder.chosen == (geteuid() == 0 ? "hostKernel" : "shellOnly"))
        if geteuid() != 0 {
            #expect(report.hostKernelBlocker == "the kernel refused this process as the gate's writer")
        }
    }

    @Test("each way the host or the configuration fails to line up is named, and the daemon stays shell-only")
    func blockers() async throws {
        struct Case {
            let label: String
            let host: FakeHostRoot
            var configure: (inout HydrangeadConfiguration) -> Void = { _ in }
            let expected: [String]
        }
        let cases: [Case] = [
            Case(
                label: "no writer parameter", host: try FakeHostRoot(writer: nil),
                expected: ["the host kernel's gate accepts only PID 1", "hydrangeaos_gate.writer="]),
            Case(
                label: "no gate in the kernel", host: try FakeHostRoot(gate: false),
                expected: ["the host kernel has no hydrangeaOS gate"]),
            Case(
                label: "configured writer differs",
                host: try FakeHostRoot(writer: "/system.slice/hydrangead.service/"),
                configure: { $0.workspaces.writerCgroup = "/other.slice/hydrangead.service" },
                expected: [
                    "the kernel's hydrangeaos_gate.writer is /system.slice/hydrangead.service "
                        + "(as trimmed at boot), but this daemon is configured for /other.slice/hydrangead.service"
                ]),
            Case(
                label: "a trailing slash is not a difference", host: try FakeHostRoot(writer: "/system.slice/hydrangead.service/"),
                expected: []),
            Case(
                label: "workspace cgroups inside the writer", host: try FakeHostRoot(),
                configure: { $0.workspaces.cgroupParent = "/system.slice/hydrangead.service/ws" },
                expected: ["the workspace cgroups (/system.slice/hydrangead.service/ws) are inside the writer cgroup"]),
            Case(
                label: "daemon outside the writer cgroup",
                host: try FakeHostRoot(cgroup: "/user.slice/session-1.scope"),
                expected: ["this process's cgroup /user.slice/session-1.scope is not /system.slice/hydrangead.service or below it"]),
            Case(
                label: "no CAP_MAC_ADMIN",
                host: try FakeHostRoot(capabilities: FakeHostRoot.withoutMACAdmin),
                expected: ["this process lacks CAP_MAC_ADMIN"]),
            Case(
                label: "capabilities but not uid 0", host: try FakeHostRoot(uid: 1000),
                expected: ["run hydrangead as uid 0 (this process is uid 1000)"]),
            Case(
                label: "the OCI runtime is missing", host: try FakeHostRoot(),
                configure: { $0.workspaces.runtime = "no-such-oci-runtime-d1s3" },
                expected: ["the OCI runtime no-such-oci-runtime-d1s3 is not installed: install the crun package"]),
        ]
        for testCase in cases {
            defer { testCase.host.remove() }
            let report = await Self.probe(testCase.host, testCase.configure)
            if testCase.expected.isEmpty {
                #expect(report.ladder.chosen == "hostKernel", Comment(rawValue: testCase.label))
                continue
            }
            #expect(report.ladder.chosen == "shellOnly", Comment(rawValue: testCase.label))
            let blocker = report.hostKernelBlocker ?? ""
            for fragment in testCase.expected {
                #expect(blocker.contains(fragment), Comment(rawValue: "\(testCase.label): \(blocker)"))
            }
            // --check shows the same reason on its gate line, its rung line and the rung section.
            let text = report.rendered()
            #expect(text.contains("rung 2 hostKernel: skipped: \(blocker)"), Comment(rawValue: testCase.label))
            #expect(text.contains("not in use: \(blocker)"), Comment(rawValue: testCase.label))
            #expect(text.contains("launchers: host\n"), Comment(rawValue: testCase.label))
            #expect(report.profile.offers.map(\.workspaceClass) == [.host], Comment(rawValue: testCase.label))
        }
    }

    @Test("the daemon registers the container provider only when the ladder takes rung 2, and says why not")
    func providerFollowsTheLadder() async throws {
        let base = "/tmp/hyd-\(UUID().uuidString.prefix(8).lowercased())"
        defer { try? FileManager.default.removeItem(atPath: base) }
        let good = try FakeHostRoot()
        let bad = try FakeHostRoot(writer: nil)
        defer {
            good.remove()
            bad.remove()
        }

        let onRung2 = HydrangeadDaemon(configuration: good.configuration(under: base))
        #expect(onRung2.containerProvider != nil)
        #expect(onRung2.workspaces.servesContainers)
        #expect(onRung2.gate != nil)
        let status = await onRung2.controlStatus()
        #expect(status.rung == "hostKernel")
        #expect(status.rungBlocker == nil)
        #expect(onRung2.workspaceHost.guestContract.control?.guestPath == "/run/hydrangea/control.sock")
        #expect(onRung2.workspaceHost.guestContract.control?.bridgePort == 9099)
        await onRung2.toolServer.stop()

        let shellOnly = HydrangeadDaemon(configuration: bad.configuration(under: base))
        #expect(shellOnly.containerProvider == nil)
        #expect(!shellOnly.workspaces.servesContainers)
        let blocked = await shellOnly.controlStatus()
        #expect(blocked.rung == "shellOnly")
        #expect(blocked.rungBlocker?.contains("accepts only PID 1") == true)
        // The shell-only daemon still prepares and refuses a container placement cleanly.
        let spec = ContainerSpec(
            name: "c", image: "i", mounts: [], workdir: "/", env: [:], idleTimeout: 1,
            agentHomeStaging: "/s", agentHomeWritable: "/h")
        await #expect(throws: WorkspaceExecError.noProvider(.sessionContainer)) {
            _ = try await shellOnly.workspaces.prepare(
                .container(spec), session: SessionID(rawValue: "S-1"), endpoint: nil)
        }
        await shellOnly.toolServer.stop()
    }

    @Test("the gate attaches only the host-kernel engine to the daemon's coordinator")
    func attachment() throws {
        let base = "/tmp/hyd-\(UUID().uuidString.prefix(8).lowercased())"
        let host = HydrangeadWorkspaceHost(
            configuration: HydrangeadConfiguration(), sessions: HydrangeadSessionTable(), gated: true)
        #expect(host.gate != nil)
        let kernel = HydrangeadHostKernel(
            configuration: HydrangeadConfiguration(
                stateDirectory: base + "/state", runtimeDirectory: base + "/run"),
            execGate: host.gate)
        #expect(host.gateAttachment(for: kernel.engine) is HydrangeaGateEngineAttachment)
        #expect(HydrangeadWorkspaceHost(configuration: HydrangeadConfiguration(), sessions: HydrangeadSessionTable())
            .gateAttachment(for: kernel.engine) == nil)
    }
}

/// Whether this machine can run real containers: root, `crun`, a static `busybox` and a writable
/// cgroup2 mount (the same bar as K2's own crun suite).
enum RealContainers {
    static let busybox = (["/bin/busybox", "/usr/bin/busybox"] as [String]).first { access($0, X_OK) == 0 }

    static var available: Bool {
        let crun = (["/usr/bin/crun", "/usr/local/bin/crun", "/usr/sbin/crun"] as [String]).contains {
            access($0, X_OK) == 0
        }
        guard geteuid() == 0, busybox != nil, crun else { return false }
        let probe = "/sys/fs/cgroup/d1s3-probe-\(getpid())"
        guard mkdir(probe, 0o755) == 0 else { return false }
        rmdir(probe)
        return true
    }
}

@Suite("hydrangead on rung 2 under real crun", .enabled(if: RealContainers.available), .serialized)
struct HydrangeadRungTwoCrunTests {
    @Test("a v1 lease, then an exec through the host-kernel provider in a crun container")
    func leaseThenExec() async throws {
        let base = "/tmp/hyd-\(UUID().uuidString.prefix(8).lowercased())"
        defer { try? FileManager.default.removeItem(atPath: base) }
        let host = try FakeHostRoot()
        defer { host.remove() }
        let template = base + "/rootfs-busybox"
        let busybox = try #require(RealContainers.busybox)
        try FileManager.default.createDirectory(atPath: template + "/bin", withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: busybox, toPath: template + "/bin/busybox")
        for applet in ["sh", "cat", "id", "sleep", "echo", "test", "ls"] {
            try FileManager.default.createSymbolicLink(
                atPath: template + "/bin/" + applet, withDestinationPath: "busybox")
        }

        let parent = "/d1s3-test-\(getpid())"
        defer { rmdir("/sys/fs/cgroup" + parent) }
        var configuration = host.configuration(under: base, cgroupParent: parent, runtime: "crun")
        configuration.workspaces.cgroupMount = "/sys/fs/cgroup"
        configuration.workspaces.image = "busybox"
        configuration.workspaces.rootfsDirectories = ["busybox": template]
        let daemon = HydrangeadDaemon(configuration: configuration)
        #expect(daemon.containerProvider != nil)
        try await daemon.start()

        // The control socket reports the rung.
        let client = try await HydrangeadControlClient.connect(
            path: configuration.controlSocketPath, client: "tests")
        defer { client.close() }
        let status = try await client.status()
        #expect(status.rung == "hostKernel")
        #expect(status.rungBlocker == nil)
        let check = try await client.check()
        #expect(check.contains("rung 2 hostKernel: CHOSEN"))
        #expect(check.contains("offer sessionContainer: engine linux.hostKernel"))

        // A lease over v1 (host placement is what the wire carries).
        let v1 = try await client.openLease(ControlLeaseOpen(sessionID: SessionID(rawValue: "S-V1"), backend: .codex))
        #expect(v1.socketPath == configuration.toolSocketPath)
        #expect(try await client.releaseLease(token: try ToolEndpointLeaseCoding.decode(v1.lease).token))

        // A container lease for the session, and an exec through the provider.
        let session = SessionID(rawValue: "AAAAAAAA-2222-0000-0000-000000000002")
        let socketDirectory = base + "/s"
        try FileManager.default.createDirectory(atPath: socketDirectory, withIntermediateDirectories: true)
        let spec = ContainerSpec(
            name: "d1s3", image: "busybox", mounts: [], workdir: "/", env: [:], idleTimeout: 60,
            agentHomeStaging: "/s", agentHomeWritable: "/h",
            relayedSockets: [.init(name: "control", hostPath: socketDirectory + "/control.sock")])
        let lease = try await daemon.leaseForClient(
            session: session, backend: .codex, placement: .container(spec))
        #expect(lease.url.contains(":9099/"))
        let workspace = try await daemon.workspaces.prepare(
            .container(spec), session: session, endpoint: lease)
        #expect(workspace.containerName == "d1s3")
        #expect(workspace.leaseID != nil)
        // The control socket is the tool server's listener, bound before the container started.
        #expect(await daemon.toolServer.isListening(unixSocketPath: socketDirectory + "/control.sock"))

        let handle = try await daemon.workspaces.launch(
            ProcessSpec(
                executable: "/bin/sh",
                args: ["-c", "id -u; cat /proc/self/cgroup; test -S /run/hydrangea/control.sock && echo socket; test -e /run/hydrangea/control.sock && echo mounted"],
                cwd: "/", env: [:], stdinMode: .closed),
            in: workspace, as: WorkspaceUser(uid: 1000, gid: 1000))
        var lines: [String] = []
        for try await line in handle.stdoutLines { lines.append(String(decoding: line, as: UTF8.self)) }
        #expect(await handle.wait() == 0)
        #expect(lines.first == "1000")
        #expect(lines.dropFirst().first?.hasPrefix("0::/exec-") == true)
        #expect(lines.contains("socket"))
        #expect(lines.contains("mounted"))

        // The session's exec cgroup was bound as the gate subject before the process ran, and the
        // daemon's coordinator holds the container's gate.
        #expect(await daemon.gate?.status(container: "d1s3") != nil)

        // The agent reaches the tool endpoint through the bind-mounted socket: the listener is the
        // host side of the file the container sees.
        let released = await daemon.workspaces.heldLeaseCount
        #expect(released == 1)
        await daemon.workspaces.release(workspace, attachment: nil)
        #expect(await daemon.workspaces.heldLeaseCount == 0)
        let containers = await daemon.hostKernel.engine.list()
        #expect(containers == ["d1s3"])

        // Stopping the daemon takes its containers down, so none outlives the gate that watches it.
        await daemon.stop()
        #expect(await daemon.hostKernel.engine.list().isEmpty)
        #expect(access("/sys/fs/cgroup\(parent)/d1s3", F_OK) != 0)
        _ = await daemon.hostKernel.engine.remove(name: "d1s3")
    }
}
#endif
