#if os(Linux)
import Containerization
import ContainerizationOCI
import Foundation
import Glibc
import HydrangeaProtocol
import HydrangeaWorkspaces
import NIOCore
import NIOPosix

/// Rung 1 of the Linux ladder (C1 plan §4.2–4.3, slice L2): every container is a cloud-hypervisor
/// microVM running the vendored `LinuxContainer` over ``CloudHypervisorVirtualMachineManager``, so
/// the guest side (vminitd, the per-exec cgroups, the socket relays, the kernel gate) is exactly the
/// Darwin engine's.
///
/// - The rootfs is the image unpacked once into an ext4 (``MicroVMArtifactCache``, keyed by
///   reference) and cloned per container with a reflink where the filesystem has them; the clone is
///   kept across stops, so a restart is fast and skips the seed.
/// - The spec's mounts are virtio-fs shares at their identical host paths; relayed sockets cross
///   hybrid vsock (the relay dials the host socket per guest connection, so the control channel is
///   relayed after start, as on Darwin).
/// - Execs carry the Darwin engine's privilege rule: a non-root exec gets no capabilities and
///   `noNewPrivileges`.
/// - ``gateTransport(name:)`` hands the portable coordinator the guest gate of the current VM
///   generation.
///
/// Mechanism only: idle stops, leases and admission are the managers' business above it.
public actor MicroVMContainerEngine: ContainerWorkspaceEngine {
    public struct Configuration: Sendable {
        /// Per-container rootfs clones (`<stateRoot>/containers/<name>`).
        public var stateRoot: String
        /// Per-VM sockets and logs; short (Unix socket paths are at most 107 bytes).
        public var runRoot: String
        public var artifacts: MicroVMArtifactCache
        public var kernelReference: String
        public var initfsReference: String
        /// The image `prefetchDefaultImage()` and friends act on.
        public var defaultImage: String
        /// A local kernel image or initfs ext4 used instead of the pulled one (a developer kernel).
        public var kernelOverride: String?
        public var initfsOverride: String?
        /// Appended to the vendored kernel defaults (`lockdown=integrity`, the LSM list).
        public var kernelArguments: [String]
        public var launcher: any CloudHypervisorLauncher
        /// Checked by `probe()`; `nil` skips the check (a host that brings its own launcher).
        public var binaries: CloudHypervisorBinaries?
        public var virtioFSSandbox: VirtioFSSandbox
        public var balloon: Bool
        /// `nil` = no network device (loopback only).
        public var network: (any MicroVMNetworkProvider)?
        public var guestContract: WorkspaceGuestContract?
        /// The host's seed script for a fresh clone.
        public var provisioner: (any WorkspaceProvisioner)?
        /// Binds each attributed exec before it starts (the host's gate coordinator).
        public var execGate: (any WorkspaceExecGate)?
        /// Advertised in the profile; `nil` = unbounded.
        public var capacity: Int?
        public var agentTimeout: Duration
        public var group: any EventLoopGroup

        public init(
            stateRoot: String, runRoot: String, artifacts: MicroVMArtifactCache,
            kernelReference: String, initfsReference: String, defaultImage: String,
            kernelOverride: String? = nil, initfsOverride: String? = nil,
            kernelArguments: [String] = ["lockdown=integrity", "oops=panic"],
            launcher: any CloudHypervisorLauncher = CloudHypervisorProcessLauncher(),
            binaries: CloudHypervisorBinaries? = CloudHypervisorBinaries(),
            virtioFSSandbox: VirtioFSSandbox = .current, balloon: Bool = true,
            network: (any MicroVMNetworkProvider)? = nil, guestContract: WorkspaceGuestContract? = nil,
            provisioner: (any WorkspaceProvisioner)? = nil, execGate: (any WorkspaceExecGate)? = nil,
            capacity: Int? = nil, agentTimeout: Duration = .seconds(30),
            group: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton
        ) {
            self.stateRoot = stateRoot
            self.runRoot = runRoot
            self.artifacts = artifacts
            self.kernelReference = kernelReference
            self.initfsReference = initfsReference
            self.defaultImage = defaultImage
            self.kernelOverride = kernelOverride
            self.initfsOverride = initfsOverride
            self.kernelArguments = kernelArguments
            self.launcher = launcher
            self.binaries = binaries
            self.virtioFSSandbox = virtioFSSandbox
            self.balloon = balloon
            self.network = network
            self.guestContract = guestContract
            self.provisioner = provisioner
            self.execGate = execGate
            self.capacity = capacity
            self.agentTimeout = agentTimeout
            self.group = group
        }
    }

    struct Live {
        let container: LinuxContainer
        let gateway: String?
        let generation: UInt64
    }

    public nonisolated let kind: WorkspaceEngineKind = .linuxCloudHypervisor
    public nonisolated let configuration: Configuration
    static let captureLimit = 64 * 1024

    private var manager: CloudHypervisorVirtualMachineManager?
    private var live: [String: Live] = [:]
    private var specs: [String: ContainerSpec] = [:]
    private var starting: [String: Task<WorkspaceStarted, Error>] = [:]
    private var progress: WorkspaceDownloadProgress?
    /// Where the engine reports attributed execs and stops for the trace (C3 E1); a no-op without
    /// a sink.
    private nonisolated let observer = WorkspaceEngineObserver()

    public func setObservationSink(_ sink: (any WorkspaceObservationSink)?) async {
        observer.setSink(sink)
    }

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    public nonisolated var localStorageRoot: URL? {
        URL(fileURLWithPath: configuration.stateRoot, isDirectory: true)
    }

    nonisolated func containerDirectory(_ name: String) -> String {
        configuration.stateRoot + "/containers/" + name
    }

    nonisolated func clonePath(_ name: String) -> String {
        containerDirectory(name) + "/rootfs.ext4"
    }

    // MARK: Profile

    public func probe() async -> WorkspaceHostProfile {
        let classes = WorkspaceClass.allCases.filter(\.isContainer)
        if let binaries = configuration.binaries {
            var missing: String?
            if binaries.cloudHypervisorVersion() == nil {
                missing = "cloud-hypervisor is not installed: install the cloud-hypervisor package"
            } else if !CloudHypervisorBinaries.isInstalled(binaries.virtiofsd) {
                missing = "virtiofsd is not installed: install the virtiofsd package"
            }
            if let missing {
                return WorkspaceHostProfile(
                    offers: [], unavailable: Dictionary(uniqueKeysWithValues: classes.map { ($0, missing) }))
            }
        }
        let architecture = LinuxKernelIdentity.normalizedArchitecture(
            HostKernelOCILayoutRootfs.hostArchitecture)
        return WorkspaceHostProfile(
            offers: classes.map {
                .init(
                    workspaceClass: $0, engine: kind, nativeArchitectures: [architecture],
                    capacity: configuration.capacity, inUse: live.count, coverage: .containerWithShell,
                    kernelGate: .unavailable("reported per container once it runs"))
            })
    }

    // MARK: Lifecycle

    public func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        let name = spec.name
        if let task = starting[name] { return try await task.value }
        // The in-flight entry is cleared by the start itself, on this actor, the moment it ends,
        // and only if it is still its own entry (OPT-0.7.5): a caller's resumption plays no part.
        // The task runs on this actor, and only after this call suspends, so the entry it reads
        // first is the one set below.
        let task = Task {
            let own = starting[name]
            defer { if let own, starting[name] == own { starting[name] = nil } }
            return try await start(spec)
        }
        starting[name] = task
        return try await task.value
    }

    /// The shared VM manager, built once from the kernel and initfs (pulled by reference, or the
    /// local overrides).
    func sharedManager() async throws -> CloudHypervisorVirtualMachineManager {
        if let manager { return manager }
        let report: @Sendable (WorkspaceDownloadProgress) -> Void = { update in
            Task { await self.setProgress(update) }
        }
        let kernelPath: String
        if let path = configuration.kernelOverride {
            kernelPath = path
        } else {
            kernelPath = try await configuration.artifacts.artifact(
                .kernel, configuration.kernelReference, progress: report
            ).path
        }
        let initfsPath: String
        if let path = configuration.initfsOverride {
            initfsPath = path
        } else {
            initfsPath = try await configuration.artifacts.artifact(
                .initfs, configuration.initfsReference, progress: report
            ).path
        }
        progress = nil
        let platform: SystemPlatform = MicroVMRegistryFetcher.hostPlatform
        var kernel = Kernel(path: URL(fileURLWithPath: kernelPath), platform: platform)
        kernel.commandLine.kernelArgs += configuration.kernelArguments
        let manager = CloudHypervisorVirtualMachineManager(
            configuration: .init(
                kernel: kernel,
                initialFilesystem: .block(format: "ext4", source: initfsPath, destination: "/", options: ["ro"]),
                runRoot: configuration.runRoot, launcher: configuration.launcher,
                virtioFSSandbox: configuration.virtioFSSandbox, balloon: configuration.balloon,
                agentTimeout: configuration.agentTimeout, group: configuration.group))
        self.manager = manager
        return manager
    }

    private func start(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        let name = spec.name
        if let existing = live[name] {
            if specs[name] == spec {
                return WorkspaceStarted(name: name, hostGateway: existing.gateway, generation: existing.generation)
            }
            await stop(name: name)
        }
        let manager = try await sharedManager()
        let template = try await configuration.artifacts.artifact(.rootfs, spec.image) { update in
            Task { await self.setProgress(update) }
        }
        progress = nil
        let freshlyCloned = try clone(template.path, to: clonePath(name))
        let seed = configuration.provisioner?.seed(for: spec)
        let needsSeed = seed.map { freshlyCloned || recordedSeedRecipe(name) != $0.recipe } ?? false

        let contract = configuration.guestContract
        let relays: [(host: ContainerSpec.RelayedSocket, guest: WorkspaceGuestContract.RelayedSocket)] =
            (contract?.relayedSockets ?? []).compactMap { guest in
                spec.relayedSocket(named: guest.name).map { (host: $0, guest: guest) }
            }
        let attachment = try await configuration.network?.attach(name)
        var created: LinuxContainer?
        do {
            let container = try LinuxContainer(
                name, rootfs: .block(format: "ext4", source: clonePath(name), destination: "/"),
                vmm: manager
            ) { config in
                config.process.arguments = Self.initArguments(relays: relays.map(\.guest), contract: contract)
                config.cpus = spec.cpus
                config.memoryInBytes = UInt64(spec.memoryGiB) << 30
                if let attachment {
                    config.interfaces = [attachment.interface]
                    config.dns = DNS(nameservers: attachment.nameservers)
                }
                for mount in spec.mounts {
                    config.mounts.append(
                        .share(source: mount.host, destination: mount.container,
                               options: mount.readOnly ? ["ro"] : []))
                }
                if !relays.isEmpty, contract?.control != nil {
                    config.sockets = relays.map {
                        UnixSocketConfiguration(
                            source: URL(fileURLWithPath: $0.host.hostPath),
                            destination: URL(fileURLWithPath: $0.guest.guestPath), direction: .into)
                    }
                }
            }
            created = container
            try await container.create()
            try await container.start()
        } catch {
            // create and start stop their own VM on failure; this covers one left created.
            try? await created?.stop()
            await configuration.network?.detach(name)
            throw error
        }
        guard let container = created else { throw MicroVMError.notReady(name) }
        let generation = container.generation
        live[name] = Live(container: container, gateway: attachment?.hostGateway, generation: generation)
        specs[name] = spec
        if needsSeed, let seed {
            _ = await runCapturing(
                name: name, argv: ["/bin/sh", "-c", seed.script], env: [:], user: WorkspaceUser(uid: 0, gid: 0))
            recordSeedRecipe(seed.recipe, for: name)
        }
        return WorkspaceStarted(name: name, hostGateway: attachment?.hostGateway, generation: generation)
    }

    /// The container's init, as on Darwin: hydrangeaOS images run `hydrangeaos-init` (reaping,
    /// signal forwarding, and the supervised in-guest control bridge when a control socket is
    /// relayed); other images get a restart-looped bridge under a sleep keepalive.
    static func initArguments(
        relays: [WorkspaceGuestContract.RelayedSocket], contract: WorkspaceGuestContract?
    ) -> [String] {
        let initPath = "/usr/sbin/hydrangeaos-init"
        guard let contract, contract.control != nil,
            relays.contains(where: { $0.name == WorkspaceGuestContract.controlSocketName })
        else {
            return ["/bin/sh", "-c", "if [ -x \(initPath) ]; then exec \(initPath); fi; exec /bin/sleep infinity"]
        }
        let bridgeEnv = relays.map(\.bridgeEnvPrefix).joined()
        return [
            "/bin/sh", "-c",
            "if [ -x \(initPath) ]; then \(bridgeEnv)HYDRANGEAOS_BRIDGE=1 exec \(initPath); fi; "
                + "(while true; do \(bridgeEnv)node \(contract.controlBridgeGuestPath); sleep 1; done) & "
                + "exec /bin/sleep infinity",
        ]
    }

    private func setProgress(_ update: WorkspaceDownloadProgress) { progress = update }

    /// The per-container writable rootfs: a reflink (else sparse) copy of the cached ext4. Returns
    /// whether it was made now.
    private nonisolated func clone(_ template: String, to clone: String) throws -> Bool {
        if FileManager.default.fileExists(atPath: clone) { return false }
        let partial = clone + ".partial"
        try? FileManager.default.removeItem(atPath: partial)
        try FileManager.default.createDirectory(
            atPath: (clone as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let result = try HostKernelCommand.run("cp", ["--reflink=auto", "--sparse=always", template, partial])
        guard result.status == 0 else {
            throw MicroVMError.artifact("clone of \(template) failed: \(result.output)")
        }
        try FileManager.default.moveItem(atPath: partial, toPath: clone)
        return true
    }

    private nonisolated func recordedSeedRecipe(_ name: String) -> String? {
        try? String(contentsOfFile: containerDirectory(name) + "/seed-recipe", encoding: .utf8)
    }

    private nonisolated func recordSeedRecipe(_ recipe: String, for name: String) {
        try? Data(recipe.utf8).write(to: URL(fileURLWithPath: containerDirectory(name) + "/seed-recipe"))
    }

    public func stop(name: String) async {
        guard let entry = live.removeValue(forKey: name) else { return }
        try? await entry.container.stop()
        await configuration.network?.detach(name)
        await configuration.execGate?.containerStopped(name)
        observer.containerStopped(container: name, generation: entry.generation)
    }

    @discardableResult
    public func restart(name: String) async -> Bool {
        guard let spec = specs[name] else { return false }
        await stop(name: name)
        return (try? await ensureRunning(spec)) != nil
    }

    @discardableResult
    public func remove(name: String) async -> Bool {
        await stop(name: name)
        specs[name] = nil
        try? FileManager.default.removeItem(atPath: containerDirectory(name))
        return !FileManager.default.fileExists(atPath: containerDirectory(name))
    }

    public func isRunning(_ name: String) async -> Bool { live[name] != nil }

    public func containerExists(_ name: String) async -> Bool {
        live[name] != nil || FileManager.default.fileExists(atPath: clonePath(name))
    }

    public func list() async -> [String] { live.keys.sorted() }

    // MARK: Exec

    public func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        guard let entry = live[name] else { throw MicroVMError.notRunning(name) }
        let generation = entry.generation
        exec.report(.reserving, generation: generation)
        let (outStream, outContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let (errStream, errContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let stdin = MicroVMStdin()
        let outWriter = MicroVMOutputWriter(outContinuation)
        let errWriter = MicroVMOutputWriter(errContinuation)
        let execID = "exec-\(UUID().uuidString.prefix(8))"
        let uid = exec.user?.uid ?? 0
        let gid = exec.user?.gid ?? 0
        // Bind the exec's cgroup to its session's subject before the guest creates it, so nothing
        // the session runs goes unattributed. Bounded and fail-open; maintenance execs stay unbound.
        if let attribution = exec.attribution {
            await configuration.execGate?.willStartExec(
                container: name, execID: execID, session: attribution.sessionID)
        }
        exec.report(.dialing, generation: generation)
        let process = try await entry.container.exec(execID) { p in
            p.arguments = exec.argv
            p.environmentVariables = exec.env.map { "\($0)=\($1)" }
            p.workingDirectory = exec.workdir
            p.user = ContainerizationOCI.User(uid: UInt32(uid), gid: UInt32(gid))
            // A non-root exec is the agent: it must neither hold nor regain root in its container.
            if uid != 0 {
                p.capabilities = Containerization.LinuxCapabilities()
                p.noNewPrivileges = true
            }
            p.terminal = false
            p.stdin = stdin
            p.stdout = outWriter
            p.stderr = errWriter
            p.memoryLimitInBytes = exec.memoryLimitBytes
        }
        // `LinuxProcess.start` combines createProcess, the stdio connections and startProcess.
        exec.report(.starting, generation: generation)
        do {
            try await process.start()
        } catch {
            try? await process.delete()
            throw error
        }
        exec.report(.started, generation: generation)
        // The trace (C3 E1). The guest's gate reports the exec itself when one is configured.
        observer.execStarted(
            container: name, generation: generation, execID: execID, exec: exec,
            pid: Int32(process.pid), kernelReports: configuration.execGate != nil)
        return MicroVMProcessHandle(
            process: process, stdin: stdin, stdoutWriter: outWriter, stderrWriter: errWriter,
            stdoutBytes: outStream, stderrBytes: errStream)
    }

    public func runCapturing(
        name: String, argv: [String], env: [String: String], user: WorkspaceUser
    ) async -> (exitCode: Int32, output: String)? {
        guard live[name] != nil else { return nil }
        let handle: any ProcessHandle
        do {
            handle = try await exec(name, .maintenance(argv: argv, env: env, workdir: "/", user: user))
        } catch {
            return (-1, "\(error)")
        }
        let collector = HostKernelOutputTail(limit: Self.captureLimit)
        async let out: Void = collector.drain(handle.stdoutLines)
        async let err: Void = collector.drain(handle.stderrLines)
        _ = await (out, err)
        return (await handle.wait(), collector.text)
    }

    // MARK: Readouts

    public func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? {
        guard let entry = live[name], let first = try? await entry.container.statistics() else { return nil }
        let start = ContinuousClock.now
        try? await Task.sleep(for: .milliseconds(200))
        guard let second = try? await entry.container.statistics() else { return nil }
        let elapsed = ContinuousClock.now - start
        let elapsedMicros = max(1, Double(elapsed.components.seconds) * 1_000_000
            + Double(elapsed.components.attoseconds) / 1e12)
        let cores = Double(max(1, entry.container.cpus))
        let delta = max(0, Double(second.cpu?.usageUsec ?? 0) - Double(first.cpu?.usageUsec ?? 0))
        return WorkspaceUsageSample(
            cpuPercent: delta / (elapsedMicros * cores) * 100,
            memoryUsedBytes: second.memory?.usageBytes ?? 0,
            memoryTotalBytes: second.memory?.limitBytes ?? 0,
            ioBytes: second.blockIO?.devices.reduce(0) { $0 &+ $1.readBytes &+ $1.writeBytes })
    }

    public func currentDownloadProgress() async -> WorkspaceDownloadProgress? { progress }

    /// The whole path an agent's control traffic takes, from inside the guest: TCP to the loopback
    /// bridge, one request, any bytes back (the Darwin engine's probe).
    public func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe {
        guard let port = configuration.guestContract?.control?.bridgePort else {
            return .probeFailed("the guest contract has no control socket")
        }
        let script = """
            const net = require('net');
            let done = false;
            const finish = (code, msg) => { if (done) return; done = true; console.log(msg); process.exit(code); };
            const s = net.connect(\(port), '127.0.0.1');
            s.on('connect', () => { s.write('GET /mcp HTTP/1.1\\r\\nHost: localhost\\r\\nConnection: close\\r\\n\\r\\n'); });
            s.on('data', () => finish(0, 'RESPONSIVE'));
            s.on('error', (e) => finish(2, 'REFUSED:' + (e && e.code)));
            setTimeout(() => finish(3, 'SILENT'), 3000);
            """
        guard let result = await runCapturing(
            name: name, argv: ["node", "-e", script], env: [:], user: WorkspaceUser(uid: 0, gid: 0))
        else { return .probeFailed("container isn't running") }
        switch result.exitCode {
        case 0: return .responsive
        case 2: return .bridgeUnreachable(result.output)
        case 3: return .unresponsive
        default: return .probeFailed("exit \(result.exitCode): \(result.output)")
        }
    }

    /// Stops every VM (each holds a TAP on the shared bridge), then drops the bridge state; clones
    /// and specs stay, so the next start is a fast recreate.
    public func resetNetwork() async {
        for name in live.keys.sorted() { await stop(name: name) }
        await configuration.network?.reset()
    }

    public func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
        guard let entry = live[name] else {
            return WorkspaceExitDiagnosis(running: false, oomKills: nil, sample: nil)
        }
        var stats = try? await entry.container.statistics()
        if stats == nil {
            try? await Task.sleep(for: .milliseconds(300))
            stats = try? await entry.container.statistics()
        }
        guard let stats else {
            return WorkspaceExitDiagnosis(running: true, probeUnanswered: true, oomKills: nil, sample: nil)
        }
        return WorkspaceExitDiagnosis(
            running: true, oomKills: stats.memoryEvents.map { Int($0.oomKill) },
            sample: stats.memory.map {
                WorkspaceResourceSample(memoryUsedBytes: $0.usageBytes, memoryTotalBytes: $0.limitBytes)
            })
    }

    public func removeDefaultRootfs() async {
        await configuration.artifacts.remove(.rootfs, configuration.defaultImage)
    }

    public func prefetchDefaultImage() async {
        _ = try? await configuration.artifacts.artifact(.rootfs, configuration.defaultImage) { update in
            Task { await self.setProgress(update) }
        }
        progress = nil
    }

    public func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus {
        await configuration.artifacts.updateStatus(.rootfs, configuration.defaultImage)
    }

    public func gateTransport(name: String) async -> (any HydrangeaGateTransport)? {
        guard let entry = live[name] else { return nil }
        return MicroVMGateTransport(container: entry.container, generationID: "\(name)-\(entry.generation)")
    }

    // MARK: Host maintenance

    public func reconcileDisk(keep: WorkspaceKeepSet) async {
        let root = configuration.stateRoot + "/containers"
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] {
            guard !keep.keeps(name), starting[name] == nil, live[name] == nil else { continue }
            specs[name] = nil
            try? FileManager.default.removeItem(atPath: root + "/" + name)
        }
    }

    /// Each VM's balloon has free-page reporting on, so freed guest pages return to the host as
    /// they are freed; there is no target to retarget.
    public func reclaimMemoryNow() async {}

    public func stopAllForRelocation() async {
        for name in live.keys.sorted() { await stop(name: name) }
    }
}
#endif
