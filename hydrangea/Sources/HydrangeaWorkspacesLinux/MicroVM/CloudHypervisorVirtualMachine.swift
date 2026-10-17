#if os(Linux)
import Containerization
import ContainerizationError
import ContainerizationExtras
import Foundation
import Glibc
import NIOCore
import NIOPosix

/// The vendored `VirtualMachineManager` over cloud-hypervisor (C1 plan §0.4, §4.2, slice L2): one VM
/// per container, booting the hydrangeaOS kernel directly with the vminitd initfs as `/dev/vda`. It
/// is what makes the vendored `LinuxContainer`, `LinuxProcess`, the `Vminitd` client, the socket
/// relays and the gate RPCs run unchanged on a Linux host.
public struct CloudHypervisorVirtualMachineManager: VirtualMachineManager {
    public struct Configuration: Sendable {
        public var kernel: Kernel
        /// The vminitd initfs as a read-only ext4 block mount.
        public var initialFilesystem: Containerization.Mount
        /// Per-VM run directories (sockets, logs, the share staging directory). Keep it short: a
        /// Unix socket path is at most 107 bytes and the vsock listener paths add `_<port>`.
        public var runRoot: String
        public var launcher: any CloudHypervisorLauncher
        public var virtioFSSandbox: VirtioFSSandbox
        /// Attach a balloon with free-page reporting, so idle guest memory returns to the host.
        public var balloon: Bool
        /// Keep the guest console (`hvc0`) in `<run>/console.log`.
        public var consoleLog: Bool
        public var startTimeout: Duration
        public var agentTimeout: Duration
        public var stopGrace: Duration
        public var group: any EventLoopGroup

        public init(
            kernel: Kernel, initialFilesystem: Containerization.Mount, runRoot: String,
            launcher: any CloudHypervisorLauncher = CloudHypervisorProcessLauncher(),
            virtioFSSandbox: VirtioFSSandbox = .current, balloon: Bool = true, consoleLog: Bool = true,
            startTimeout: Duration = .seconds(10), agentTimeout: Duration = .seconds(30),
            stopGrace: Duration = .seconds(3),
            group: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton
        ) {
            self.kernel = kernel
            self.initialFilesystem = initialFilesystem
            self.runRoot = runRoot
            self.launcher = launcher
            self.virtioFSSandbox = virtioFSSandbox
            self.balloon = balloon
            self.consoleLog = consoleLog
            self.startTimeout = startTimeout
            self.agentTimeout = agentTimeout
            self.stopGrace = stopGrace
            self.group = group
        }
    }

    public let configuration: Configuration

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    public func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
        let vm = config.configuration
        guard !vm.nestedVirtualization else {
            throw ContainerizationError(
                .unsupported, message: "nested virtualization is not offered on cloud-hypervisor microVMs")
        }
        // The run directory is named for the workload so a restart reuses it; a hash keeps socket
        // paths short whatever the container name.
        let id = vm.mountsByID.keys.sorted().first ?? UUID().uuidString
        let run = configuration.runRoot + "/" + MicroVMArtifactCache.key(id).suffix(12)
        return try CloudHypervisorInstance(
            vm: vm, runDirectory: run, configuration: configuration)
    }
}

/// One cloud-hypervisor VM: a `virtiofsd` for the `virtiofs` tag, the VMM process and its API.
public final class CloudHypervisorInstance: VirtualMachineInstance, @unchecked Sendable {
    public typealias Agent = Vminitd

    public let runDirectory: String
    public let configuration: CloudHypervisorVirtualMachineManager.Configuration
    private let vm: VMConfiguration
    private let lock = NSLock()
    private var _state: VirtualMachineInstanceState = .stopped
    private var _mounts: [String: [AttachedFilesystem]]
    private var hotplugged: [String: [VirtioFSShare]] = [:]
    private var vmm: (any MicroVMChildProcess)?
    private var virtiofsd: (any MicroVMChildProcess)?
    /// The block devices in `vm.create` order: the initfs, then each workload's block mounts.
    let disks: [CloudHypervisorVMConfig.Disk]
    let shares: [VirtioFSShare]
    let interfaces: [any CloudHypervisorInterface]

    public var apiSocket: String { runDirectory + "/api.sock" }
    public var vsockSocket: String { runDirectory + "/vsock.sock" }
    public var virtioFSSocket: String { runDirectory + "/fs.sock" }
    public var stagingDirectory: String { runDirectory + "/share" }
    public var api: CloudHypervisorAPIClient { CloudHypervisorAPIClient(socketPath: apiSocket) }

    init(
        vm: VMConfiguration, runDirectory: String,
        configuration: CloudHypervisorVirtualMachineManager.Configuration
    ) throws {
        self.vm = vm
        self.runDirectory = runDirectory
        self.configuration = configuration

        // Block devices get /dev/vda, vdb, … in the order they are attached, exactly as the VZ
        // instance allocates them; workloads are walked in a fixed order.
        let allocator = Character.blockDeviceTagAllocator()
        var disks: [CloudHypervisorVMConfig.Disk] = []
        if configuration.initialFilesystem.isBlock {
            _ = try allocator.allocate()
            disks.append(.init(path: configuration.initialFilesystem.source, readonly: true, id: "initfs"))
        }
        var attachments: [String: [AttachedFilesystem]] = [:]
        var shares: [VirtioFSShare] = []
        for id in vm.mountsByID.keys.sorted() {
            var attached: [AttachedFilesystem] = []
            for mount in vm.mountsByID[id] ?? [] {
                attached.append(try AttachedFilesystem(mount: mount, allocator: allocator))
                if mount.isBlock {
                    disks.append(.init(
                        path: mount.source, readonly: mount.options.contains("ro"), id: "disk\(disks.count)"))
                }
                if case .virtiofs = mount.runtimeOptions {
                    let share = try VirtioFSShare(mount)
                    guard FileManager.default.fileExists(atPath: share.source) else {
                        throw ContainerizationError(.notFound, message: "directory \(share.source) does not exist")
                    }
                    if !shares.contains(where: { $0.name == share.name }) { shares.append(share) }
                }
            }
            attachments[id] = attached
        }
        self._mounts = attachments
        self.disks = disks
        self.shares = shares
        self.interfaces = try vm.interfaces.map {
            guard let interface = $0 as? any CloudHypervisorInterface else {
                throw ContainerizationError(
                    .invalidArgument, message: "interface type not supported by cloud-hypervisor")
            }
            return interface
        }
    }

    public var state: VirtualMachineInstanceState { lock.withLock { _state } }

    public var mounts: [String: [AttachedFilesystem]] { lock.withLock { _mounts } }

    /// The kernel command line: the vendored defaults, then what the VZ instance appends (vminitd as
    /// init, the ext4 initfs as a read-only root), then vminitd's own arguments after `--`.
    public var commandLine: String {
        var arguments = configuration.kernel.commandLine.kernelArgs
        arguments += ["init=/sbin/vminitd", "ro", "rootfstype=ext4", "root=/dev/vda"]
        if !configuration.kernel.commandLine.initArgs.isEmpty {
            arguments.append("--")
            arguments += configuration.kernel.commandLine.initArgs
        }
        return arguments.joined(separator: " ")
    }

    /// The `vm.create` body.
    public var vmConfig: CloudHypervisorVMConfig {
        let mib: UInt64 = 1 << 20
        let memory = (vm.memoryInBytes + mib - 1) & ~(mib - 1)
        return CloudHypervisorVMConfig(
            cpus: .init(bootVCPUs: vm.cpus, maxVCPUs: vm.cpus),
            memory: .init(size: memory, shared: true),
            payload: .init(kernel: configuration.kernel.path.path, cmdline: commandLine),
            disks: disks,
            fs: [.init(tag: "virtiofs", socket: virtioFSSocket, id: "virtiofs")],
            net: interfaces.isEmpty ? nil : interfaces.enumerated().map { index, interface in
                var net = interface.netConfig
                net.id = net.id ?? "net\(index)"
                return net
            },
            vsock: .init(cid: 3, socket: vsockSocket, id: "vsock"),
            balloon: configuration.balloon ? .init(size: 0) : nil,
            serial: .off,
            console: configuration.consoleLog ? .file(runDirectory + "/console.log") : .null,
            rng: .init())
    }

    var virtioFSPlan: VirtioFSPlan {
        VirtioFSPlan(
            socket: virtioFSSocket, stagingDirectory: stagingDirectory,
            log: runDirectory + "/virtiofsd.log", shares: shares, sandbox: configuration.virtioFSSandbox)
    }

    // MARK: Lifecycle

    public func start() async throws {
        try lock.withLock {
            guard _state == .stopped else {
                throw ContainerizationError(.invalidState, message: "virtual machine is not stopped \(_state)")
            }
            _state = .starting
        }
        do {
            try await boot()
            lock.withLock { _state = .running }
        } catch {
            await tearDown()
            lock.withLock { _state = .stopped }
            throw error
        }
    }

    private func boot() async throws {
        let fm = FileManager.default
        try? fm.removeItem(atPath: runDirectory)
        try fm.createDirectory(atPath: stagingDirectory, withIntermediateDirectories: true)

        let plan = virtioFSPlan
        let daemon = try configuration.launcher.launchVirtioFS(plan)
        lock.withLock { virtiofsd = daemon }
        try await waitUntil("virtiofsd's socket", child: daemon) {
            fm.fileExists(atPath: plan.socket)
        }

        let vmm = try configuration.launcher.launchVMM(
            apiSocket: apiSocket, log: runDirectory + "/cloud-hypervisor.log")
        lock.withLock { self.vmm = vmm }
        let api = api
        try await waitUntil("cloud-hypervisor's API socket", child: vmm) {
            (try? api.ping()) != nil
        }
        try api.create(vmConfig)
        try api.boot()

        // vminitd is up once its vsock port accepts a handshake.
        let deadline = ContinuousClock.now + configuration.agentTimeout
        var lastError: (any Error)?
        while ContinuousClock.now < deadline {
            if let status = vmm.exitStatus {
                throw MicroVMError.notReady("cloud-hypervisor exited (\(status)) during boot: \(vmm.logTail())")
            }
            do {
                let handle = try HybridVsock.dial(device: vsockSocket, port: Vminitd.port, timeout: .seconds(1))
                try? handle.close()
                return
            } catch {
                lastError = error
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        throw MicroVMError.agentUnreachable(
            "no answer on vsock port \(Vminitd.port) within \(configuration.agentTimeout): \(lastError.map { "\($0)" } ?? "")")
    }

    /// Poll `ready` until it holds, failing fast (with the child's log) if the child exits first.
    private func waitUntil(
        _ what: String, child: any MicroVMChildProcess, ready: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + configuration.startTimeout
        while !ready() {
            if let status = child.exitStatus {
                let log = child.logTail()
                if MicroVMError.isHypervisorUnavailable(log) { throw MicroVMError.hypervisorUnavailable(log) }
                throw MicroVMError.notReady("waiting for \(what), the process exited (\(status)): \(log)")
            }
            guard ContinuousClock.now < deadline else {
                throw MicroVMError.notReady("\(what) did not appear within \(configuration.startTimeout)")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    public func stop() async throws {
        try lock.withLock {
            guard _state == .running else {
                throw ContainerizationError(.invalidState, message: "vm is not running")
            }
            _state = .stopping
        }
        await tearDown()
        lock.withLock { _state = .stopped }
    }

    /// Stop the guest and the VMM, then the share daemon; best-effort at every step.
    private func tearDown() async {
        let (vmm, daemon) = lock.withLock { (self.vmm, self.virtiofsd) }
        if let vmm, vmm.exitStatus == nil {
            let api = api
            try? api.shutdown()
            try? api.shutdownVMM()
            await vmm.terminate(grace: configuration.stopGrace)
        }
        await daemon?.terminate(grace: configuration.stopGrace)
        lock.withLock {
            self.vmm = nil
            self.virtiofsd = nil
            hotplugged = [:]
        }
        for path in [apiSocket, vsockSocket, virtioFSSocket] { unlink(path) }
    }

    public func pause() async throws { try api.pause() }
    public func resume() async throws { try api.resume() }

    // MARK: vsock

    public func dialAgent() async throws -> Vminitd {
        let handle = try await dial(Vminitd.port)
        do {
            return try await Vminitd(connection: handle, group: configuration.group)
        } catch {
            try? handle.close()
            throw ContainerizationError(.internalError, message: "failed to dial agent", cause: error)
        }
    }

    public func dial(_ port: UInt32) async throws -> FileHandle {
        guard state == .running || state == .starting else {
            throw ContainerizationError(.invalidState, message: "vm is not running")
        }
        let socket = vsockSocket
        do {
            return try HybridVsock.dial(device: socket, port: port)
        } catch {
            throw ContainerizationError(.internalError, message: "failed to dial vsock port \(port)", cause: error)
        }
    }

    public func listen(_ port: UInt32) throws -> VsockListener {
        try HybridVsock.listen(device: vsockSocket, port: port)
    }

    // MARK: virtio-fs hotplug

    /// Each share is bound under the running daemon's staging directory, so it appears in the guest
    /// at `/run/virtiofs/<name>` like the shares attached at boot.
    public func hotplugVirtioFS(_ mounts: [Containerization.Mount], id: String) async throws {
        guard let daemon = lock.withLock({ virtiofsd }) else {
            throw ContainerizationError(.invalidState, message: "vm is not running")
        }
        var added: [VirtioFSShare] = []
        var attachments: [AttachedFilesystem] = []
        let allocator = Character.blockDeviceTagAllocator()
        for mount in mounts {
            guard case .virtiofs = mount.runtimeOptions else { continue }
            let share = try VirtioFSShare(mount)
            guard configuration.launcher.addShare(share, to: daemon, plan: virtioFSPlan) else {
                for share in added { configuration.launcher.removeShare(share, from: daemon, plan: virtioFSPlan) }
                throw ContainerizationError(.internalError, message: "could not share \(share.source)")
            }
            added.append(share)
            attachments.append(try AttachedFilesystem(mount: mount, allocator: allocator))
        }
        lock.withLock {
            hotplugged[id, default: []] += added
            _mounts[id, default: []] += attachments
        }
    }

    public func releaseVirtioFS(id: String) async throws {
        let (daemon, shares) = lock.withLock { () -> ((any MicroVMChildProcess)?, [VirtioFSShare]) in
            defer { hotplugged[id] = nil }
            return (virtiofsd, hotplugged[id] ?? [])
        }
        guard let daemon else { return }
        for share in shares { configuration.launcher.removeShare(share, from: daemon, plan: virtioFSPlan) }
    }
}
#endif
