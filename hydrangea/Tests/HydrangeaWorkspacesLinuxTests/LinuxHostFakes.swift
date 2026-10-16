#if os(Linux)
import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import HydrangeaWorkspacesLinux

/// Every open the probe made, so tests can assert it never writes and only asks the kernel when it
/// should.
final class OpenLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(String, LinuxHostOpenMode)] = []

    func record(_ path: String, _ mode: LinuxHostOpenMode) {
        lock.lock()
        entries.append((path, mode))
        lock.unlock()
    }

    var paths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries.map(\.0)
    }

    var modes: [LinuxHostOpenMode] {
        lock.lock()
        defer { lock.unlock() }
        return entries.map(\.1)
    }
}

/// An in-memory host: files by path, explicit kinds (a fake `/dev/kvm` is a `.characterDevice`
/// entry), and scripted open results. Copies share one open log.
struct FakeLinuxHost: LinuxHostFileView {
    var files: [String: String] = [:]
    var kinds: [String: LinuxHostFileKind] = [:]
    var openResults: [String: LinuxHostOpenResult] = [:]
    var machine: String? = "aarch64"
    let log = OpenLog()

    func contents(of path: String) -> String? { files[path] }

    func kind(of path: String) -> LinuxHostFileKind? {
        kinds[path] ?? (files[path] != nil ? .regular : nil)
    }

    func open(_ path: String, mode: LinuxHostOpenMode) -> LinuxHostOpenResult {
        log.record(path, mode)
        return openResults[path] ?? (kind(of: path) == nil ? .missing : .opened)
    }

    /// A stock-kernel cloud instance: no `/dev/kvm`, securityfs mounted without the gate, a
    /// service in the init namespaces running as root with full capabilities.
    static func stockHost(cgroup: String = "/system.slice/hydrangead.service") -> FakeLinuxHost {
        var host = FakeLinuxHost()
        host.files["/proc/sys/kernel/osrelease"] = "6.8.0-45-generic\n"
        host.files["/proc/cmdline"] = "BOOT_IMAGE=/vmlinuz root=/dev/sda1 ro quiet\n"
        host.files["/proc/self/cgroup"] = "0::\(cgroup)\n"
        host.files["/proc/self/status"] = "Name:\tprobe\nUid:\t0\t0\t0\t0\nCapEff:\t000001ffffffffff\n"
        host.files["/proc/self/uid_map"] = "         0          0 4294967295\n"
        host.kinds["/sys/kernel/security"] = .directory
        host.files["/sys/kernel/security/lsm"] = "lockdown,capability,landlock,yama,apparmor"
        return host
    }

    /// A hydrangeaOS host without KVM booted with the writer parameter for `writer`.
    static func hydrangeaOSHost(
        writer: String? = "/system.slice/hydrangead.service",
        cgroup: String = "/system.slice/hydrangead.service",
        mode: String = "observe\n"
    ) -> FakeLinuxHost {
        var host = stockHost(cgroup: cgroup)
        host.files["/proc/sys/kernel/osrelease"] = "6.18.15-hydrangeaos26.07\n"
        host.files["/proc/cmdline"] =
            "console=ttyS0 lockdown=integrity root=/dev/vda ro"
            + (writer.map { " hydrangeaos_gate.writer=\($0)" } ?? "") + "\n"
        host.files["/sys/kernel/security/lsm"] =
            "lockdown,capability,hydrangeaos_gate"
        host.kinds["/sys/kernel/security/hydrangeaos_gate"] = .directory
        host.files["/sys/kernel/security/hydrangeaos_gate/mode"] = mode
        host.kinds["/sys/kernel/security/hydrangeaos_gate/rules"] = .regular
        return host
    }

    func withKVM(_ result: LinuxHostOpenResult = .opened) -> FakeLinuxHost {
        var host = self
        host.kinds["/dev/kvm"] = .characterDevice
        host.openResults["/dev/kvm"] = result
        return host
    }
}

private struct InertHandle: ProcessHandle {
    var stdoutLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var stderrLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var processID: Int32 { 1 }
    func writeLine(_ data: Data) throws {}
    func closeStdin() {}
    func sendSignal(_ sig: Int32) {}
    func wait() async -> Int32 { 0 }
}

/// A container engine that only reports offers: what the ladder reads from a filled slot.
struct SlotContainerEngine: ContainerWorkspaceEngine {
    let kind: WorkspaceEngineKind
    let classes: [WorkspaceClass]
    var gate: WorkspaceGateAvailability = .available

    func probe() async -> WorkspaceHostProfile {
        WorkspaceHostProfile(
            offers: classes.map {
                .init(
                    workspaceClass: $0, engine: kind, nativeArchitectures: ["arm64"],
                    capacity: nil, inUse: 0, coverage: .containerWithShell, kernelGate: gate)
            })
    }
    func reconcileDisk(keep: WorkspaceKeepSet) async {}
    func reclaimMemoryNow() async {}
    func stopAllForRelocation() async {}
    func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        WorkspaceStarted(name: spec.name, hostGateway: nil, generation: 1)
    }
    func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        InertHandle()
    }
    func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
        async -> (exitCode: Int32, output: String)?
    { nil }
    func stop(name: String) async {}
    func restart(name: String) async -> Bool { false }
    func remove(name: String) async -> Bool { false }
    func isRunning(_ name: String) async -> Bool { false }
    func containerExists(_ name: String) async -> Bool { false }
    func list() async -> [String] { [] }
    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? { nil }
    func currentDownloadProgress() async -> WorkspaceDownloadProgress? { nil }
    func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe { .probeFailed("slot fake") }
    func resetNetwork() async {}
    func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
        WorkspaceExitDiagnosis(running: false, oomKills: nil, sample: nil)
    }
    func removeDefaultRootfs() async {}
    func prefetchDefaultImage() async {}
    func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus { .upToDate }
}
#endif
