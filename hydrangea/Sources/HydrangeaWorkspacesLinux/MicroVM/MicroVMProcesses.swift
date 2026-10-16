#if os(Linux)
import Foundation
import Glibc

/// A host child the microVM engine owns: the `cloud-hypervisor` VMM or a `virtiofsd`.
public protocol MicroVMChildProcess: AnyObject, Sendable {
    var pid: Int32 { get }
    /// `nil` while it runs; its exit code (or 128 + signal) once reaped.
    var exitStatus: Int32? { get }
    /// What it wrote to stdout and stderr (its log), for an error message.
    func logTail() -> String
    /// SIGTERM, up to `grace`, then SIGKILL; returns once it is reaped.
    func terminate(grace: Duration) async
}

/// Where the engine's VMM and file-system daemons come from (C1 plan §4.2). The real one spawns the
/// binaries; tests put a fake cloud-hypervisor behind the same seam, so every path above it runs
/// without KVM.
public protocol CloudHypervisorLauncher: Sendable {
    /// Start `cloud-hypervisor --api-socket path=<apiSocket>`, logging to `log`.
    func launchVMM(apiSocket: String, log: String) throws -> any MicroVMChildProcess
    /// Start the `virtiofsd` behind the VM's one `virtiofs` tag, serving `plan.stagingDirectory`
    /// with each share bind-mounted under it in the daemon's private mount namespace.
    func launchVirtioFS(_ plan: VirtioFSPlan) throws -> any MicroVMChildProcess
    /// Bind `share` under the running daemon's staging directory (hotplug); `false` when it failed.
    func addShare(_ share: VirtioFSShare, to daemon: any MicroVMChildProcess, plan: VirtioFSPlan) -> Bool
    func removeShare(_ share: VirtioFSShare, from daemon: any MicroVMChildProcess, plan: VirtioFSPlan)
}

/// The host binaries a microVM needs. Both ship as `hydrangead` package dependencies (C1 plan §4.2).
public struct CloudHypervisorBinaries: Sendable, Equatable {
    public var cloudHypervisor: String
    public var virtiofsd: String
    public var unshare: String
    public var nsenter: String

    public init(
        cloudHypervisor: String = "cloud-hypervisor", virtiofsd: String = Self.defaultVirtiofsd,
        unshare: String = "unshare", nsenter: String = "nsenter"
    ) {
        self.cloudHypervisor = cloudHypervisor
        self.virtiofsd = virtiofsd
        self.unshare = unshare
        self.nsenter = nsenter
    }

    /// Debian and Fedora install `virtiofsd` outside `PATH`, in `/usr/libexec`.
    public static var defaultVirtiofsd: String {
        access("/usr/libexec/virtiofsd", X_OK) == 0 ? "/usr/libexec/virtiofsd" : "virtiofsd"
    }

    /// Whether `binary` (a name looked up on `PATH`, or a path) is an executable file.
    public static func isInstalled(_ binary: String) -> Bool {
        guard let path = try? HostKernelCommand.resolve(binary) else { return false }
        return access(path, X_OK) == 0
    }

    /// `cloud-hypervisor --version`'s answer (`cloud-hypervisor v54.0`), `nil` when it is not
    /// installed. Runs without KVM.
    public func cloudHypervisorVersion() -> String? {
        guard let result = try? HostKernelCommand.run(cloudHypervisor, ["--version"]),
            result.status == 0
        else { return nil }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The spawning launcher, over `posix_spawn`/`waitpid` like K2's runtime (never Foundation's
/// `Process`, whose exit detection hangs on descriptors a child hands on).
public struct CloudHypervisorProcessLauncher: CloudHypervisorLauncher {
    public let binaries: CloudHypervisorBinaries
    /// Extra `cloud-hypervisor` arguments (`--seccomp`, `--landlock`, `-v`).
    public let vmmArguments: [String]

    public init(binaries: CloudHypervisorBinaries = .init(), vmmArguments: [String] = []) {
        self.binaries = binaries
        self.vmmArguments = vmmArguments
    }

    public func launchVMM(apiSocket: String, log: String) throws -> any MicroVMChildProcess {
        try MicroVMSpawnedProcess.spawn(
            HostKernelCommand.resolve(binaries.cloudHypervisor),
            ["--api-socket", "path=\(apiSocket)"] + vmmArguments, log: log)
    }

    public func launchVirtioFS(_ plan: VirtioFSPlan) throws -> any MicroVMChildProcess {
        let launch = try plan.launchArguments(binaries: binaries)
        return try MicroVMSpawnedProcess.spawn(launch.binary, launch.arguments, log: plan.log)
    }

    public func addShare(
        _ share: VirtioFSShare, to daemon: any MicroVMChildProcess, plan: VirtioFSPlan
    ) -> Bool {
        guard let arguments = try? plan.addShareArguments(share, daemonPID: daemon.pid, binaries: binaries),
            let result = try? HostKernelCommand.run(binaries.nsenter, arguments)
        else { return false }
        return result.status == 0
    }

    public func removeShare(
        _ share: VirtioFSShare, from daemon: any MicroVMChildProcess, plan: VirtioFSPlan
    ) {
        guard let arguments = try? plan.removeShareArguments(share, daemonPID: daemon.pid) else {
            return
        }
        _ = try? HostKernelCommand.run(binaries.nsenter, arguments)
    }
}

/// A spawned child whose stdout and stderr go to a log file, reaped by a dedicated thread.
final class MicroVMSpawnedProcess: MicroVMChildProcess, @unchecked Sendable {
    let pid: Int32
    private let log: String
    private let lock = NSLock()
    private var status: Int32?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private init(pid: Int32, log: String) {
        self.pid = pid
        self.log = log
    }

    static func spawn(_ binary: String, _ arguments: [String], log: String) throws -> MicroVMSpawnedProcess {
        let output = open(log, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw MicroVMError.launch("cannot open \(log): \(UnixSocket.errnoText())") }
        let input = open("/dev/null", O_RDONLY | O_CLOEXEC)
        defer {
            close(output)
            close(input)
        }
        let pid: pid_t
        do {
            pid = try HostKernelSpawn.spawn(binary, arguments, stdin: input, stdout: output, stderr: output)
        } catch {
            throw MicroVMError.launch("\(binary): \(error)")
        }
        let process = MicroVMSpawnedProcess(pid: pid, log: log)
        let reaper = Thread {
            let status = HostKernelSpawn.wait(pid)
            process.finish(status)
        }
        reaper.name = "microvm-reaper-\(pid)"
        reaper.start()
        return process
    }

    var exitStatus: Int32? { lock.withLock { status } }

    func logTail() -> String {
        let data = FileManager.default.contents(atPath: log) ?? Data()
        return String(decoding: data.suffix(4096), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func finish(_ code: Int32) {
        let pending = lock.withLock {
            status = code
            defer { waiters = [] }
            return waiters
        }
        pending.forEach { $0.resume() }
    }

    private func waitForExit() async {
        await withCheckedContinuation { continuation in
            let done = lock.withLock {
                if status != nil { return true }
                waiters.append(continuation)
                return false
            }
            if done { continuation.resume() }
        }
    }

    func terminate(grace: Duration) async {
        guard exitStatus == nil else { return }
        kill(pid, SIGTERM)
        let deadline = ContinuousClock.now + grace
        while exitStatus == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if exitStatus == nil { kill(pid, SIGKILL) }
        await waitForExit()
    }
}

/// What can go wrong bringing a microVM up, each with an actionable message.
public enum MicroVMError: Error, Equatable, CustomStringConvertible {
    /// cloud-hypervisor could not open `/dev/kvm` (it exits before its API socket exists).
    case hypervisorUnavailable(String)
    case launch(String)
    /// A child exited or never became ready.
    case notReady(String)
    case agentUnreachable(String)
    case unsupported(String)
    case artifact(String)
    case notRunning(String)
    case network(String)

    public var description: String {
        switch self {
        case .hypervisorUnavailable(let log):
            return "cloud-hypervisor cannot use KVM on this host (is /dev/kvm present and is this "
                + "user in the kvm group?): \(log)"
        case .launch(let why): return "could not start a microVM process: \(why)"
        case .notReady(let why): return "microVM did not come up: \(why)"
        case .agentUnreachable(let why): return "the guest agent did not answer: \(why)"
        case .unsupported(let why): return "unsupported on cloud-hypervisor: \(why)"
        case .artifact(let why): return "microVM artifact unavailable: \(why)"
        case .notRunning(let name): return "container \(name) is not running"
        case .network(let why): return "microVM network setup failed: \(why)"
        }
    }

    /// cloud-hypervisor's own wording when it cannot open the hypervisor (as v54.0 prints it with no
    /// `/dev/kvm`: "Failed to open hypervisor interface" / "no supported hypervisor").
    static func isHypervisorUnavailable(_ log: String) -> Bool {
        log.contains("no supported hypervisor") || log.contains("Failed to open hypervisor interface")
            || log.contains("/dev/kvm")
    }
}
#endif
