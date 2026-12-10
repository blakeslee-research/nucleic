#if os(Linux)
import Foundation
import Glibc
import HydrangeaProtocol
import HydrangeaWorkspaces

/// Rung 2 of the no-KVM ladder (C1 plan §4.3, §4.3.1, slice K2): Linux containers as namespaces
/// and cgroups on a hydrangeaOS host whose kernel carries the gate, under `crun`.
///
/// - Each container is an OCI bundle under `stateRoot/containers/<name>`: a per-container clone of
///   the image's rootfs template, and a `config.json` that bind-mounts the spec's mounts at their
///   identical host paths (the worktree's git links and cwd hashes resolve unchanged) and each
///   relayed host socket at the guest contract's path.
/// - Each exec gets its own cgroup, `exec-<execID>` under the container's, created here before its
///   process starts; the host gate binds it as the session's subject (what the guest's PID 1 does
///   in a VM), then `crun exec` runs the typed ``WorkspaceExec`` in it.
/// - Readouts come from the container's cgroup v2 files.
/// - ``gateTransport(name:)`` hands the portable coordinator a transport over the host kernel's own
///   securityfs nodes, so it drives rung 2 exactly as it drives a microVM.
///
/// Mechanism only: idle stops, leases and admission are the managers' business above it.
public actor HostKernelContainerEngine: ContainerWorkspaceEngine {
    public struct Configuration: Sendable {
        /// Bundles, rootfs clones and the runtime's state (`<stateRoot>/run`).
        public var stateRoot: String
        public var cgroups: HostKernelCgroups
        public var rootfs: any HostKernelRootfsSource
        /// `nil` = `crun` on `PATH` with its state under `stateRoot/run`.
        public var runtime: (any HostKernelRuntime)?
        /// The image `prefetchDefaultImage()` and friends act on.
        public var defaultImage: String
        /// The container's init: it only has to stay alive; every real process is an exec.
        public var initArgv: [String]
        public var network: HostKernelNetwork
        /// Where each relayed socket appears inside the container (by name); `nil` relays nothing.
        public var guestContract: WorkspaceGuestContract?
        /// The host kernel's gate; `nil` runs every container ungated.
        public var gate: HostKernelGate?
        /// Binds each attributed exec before it starts (the host's gate coordinator).
        public var execGate: (any WorkspaceExecGate)?
        /// Advertised in the profile; `nil` = unbounded.
        public var capacity: Int?
        /// How long `stop` waits after SIGTERM before SIGKILL.
        public var stopGrace: Duration

        public init(
            stateRoot: String, cgroups: HostKernelCgroups, rootfs: any HostKernelRootfsSource,
            runtime: (any HostKernelRuntime)? = nil, defaultImage: String,
            initArgv: [String] = ["sleep", "infinity"], network: HostKernelNetwork = .host,
            guestContract: WorkspaceGuestContract? = nil, gate: HostKernelGate? = nil,
            execGate: (any WorkspaceExecGate)? = nil, capacity: Int? = nil,
            stopGrace: Duration = .seconds(2)
        ) {
            self.stateRoot = stateRoot
            self.cgroups = cgroups
            self.rootfs = rootfs
            self.runtime = runtime
            self.defaultImage = defaultImage
            self.initArgv = initArgv
            self.network = network
            self.guestContract = guestContract
            self.gate = gate
            self.execGate = execGate
            self.capacity = capacity
            self.stopGrace = stopGrace
        }
    }

    public nonisolated let kind: WorkspaceEngineKind = .linuxHostKernel
    public nonisolated let configuration: Configuration
    public nonisolated let runtime: any HostKernelRuntime
    /// The output `runCapturing` keeps (its tail).
    static let captureLimit = 64 * 1024

    private var specs: [String: ContainerSpec] = [:]
    private var generations: [String: UInt64] = [:]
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
        self.runtime = configuration.runtime
            ?? CrunRuntime(stateRoot: configuration.stateRoot + "/run")
    }

    public nonisolated var localStorageRoot: URL? {
        URL(fileURLWithPath: configuration.stateRoot, isDirectory: true)
    }

    nonisolated func bundle(_ name: String) -> String {
        configuration.stateRoot + "/containers/" + name
    }

    // MARK: Profile

    public func probe() async -> WorkspaceHostProfile {
        let classes = WorkspaceClass.allCases.filter(\.isContainer)
        guard await runtime.version() != nil else {
            return WorkspaceHostProfile(
                offers: [],
                unavailable: Dictionary(uniqueKeysWithValues: classes.map {
                    ($0, "the OCI runtime crun is not installed: install the crun package")
                }))
        }
        let gate: WorkspaceGateAvailability
        if let hostGate = configuration.gate {
            gate = hostGate.isSupported
                ? .available : .unavailable("the host kernel has no hydrangeaOS gate")
        } else {
            gate = .unavailable("this engine was built without the host kernel's gate")
        }
        let inUse = await list().count
        let architecture = LinuxKernelIdentity.normalizedArchitecture(
            HostKernelOCILayoutRootfs.hostArchitecture)
        return WorkspaceHostProfile(
            offers: classes.map {
                .init(
                    workspaceClass: $0, engine: kind, nativeArchitectures: [architecture],
                    capacity: configuration.capacity, inUse: inUse, coverage: .containerWithShell,
                    kernelGate: gate)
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

    private func start(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        let name = spec.name
        if let state = await runtime.state(id: name) {
            if state.isRunning, specs[name] == spec, let generation = generations[name] {
                return WorkspaceStarted(name: name, hostGateway: nil, generation: generation)
            }
            await teardown(name)
        }

        let template = try await configuration.rootfs.rootfs(for: spec.image) { update in
            Task { await self.setProgress(update) }
        }
        progress = nil
        let bundle = bundle(name)
        let rootfs = bundle + "/rootfs"
        try clone(template, to: rootfs)

        var sockets: [(host: String, guest: String)] = []
        for relayed in spec.relayedSockets {
            guard let guest = configuration.guestContract?.socket(named: relayed.name)?.guestPath
            else {
                throw HostKernelError.relayedSocket(
                    "the guest contract has no socket named \(relayed.name)")
            }
            guard access(relayed.hostPath, F_OK) == 0 else {
                throw HostKernelError.relayedSocket(
                    "\(relayed.hostPath) must exist before the container starts")
            }
            sockets.append((relayed.hostPath, guest))
        }

        try configuration.cgroups.ensureParent()
        let config = HostKernelBundle.config(
            spec: spec, rootfs: rootfs, initArgv: configuration.initArgv,
            cgroupsPath: configuration.cgroups.containerGroup(name), relayedSockets: sockets,
            network: configuration.network,
            controllers: configuration.cgroups.availableControllers())
        try FileManager.default.createDirectory(
            atPath: bundle + "/execs", withIntermediateDirectories: true)
        try HostKernelBundle.encode(config).write(to: URL(fileURLWithPath: bundle + "/config.json"))

        do {
            try await runtime.create(id: name, bundle: bundle)
            try await runtime.start(id: name)
        } catch {
            await runtime.delete(id: name)
            configuration.cgroups.removeContainerGroup(name)
            throw error
        }
        let generation = (generations[name] ?? 0) + 1
        generations[name] = generation
        specs[name] = spec
        // A scratch box binds its whole cgroup to its owner; harmless for a session container,
        // which binds per exec.
        configuration.gate?.containerCgroupCreated(
            container: name, group: configuration.cgroups.containerGroup(name))
        return WorkspaceStarted(name: name, hostGateway: nil, generation: generation)
    }

    private func setProgress(_ update: WorkspaceDownloadProgress) {
        progress = update
    }

    /// The per-container writable rootfs: a reflink clone of the template where the filesystem
    /// supports it, else a copy. Kept across stops, so a restart is fast.
    private nonisolated func clone(_ template: String, to rootfs: String) throws {
        if FileManager.default.fileExists(atPath: rootfs) { return }
        let partial = rootfs + ".partial"
        try? FileManager.default.removeItem(atPath: partial)
        try FileManager.default.createDirectory(
            atPath: (rootfs as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        let result = try HostKernelCommand.run(
            "cp", ["-a", "--reflink=auto", template, partial])
        guard result.status == 0 else {
            throw HostKernelError.rootfs("clone of \(template) failed: \(result.output)")
        }
        try FileManager.default.moveItem(atPath: partial, toPath: rootfs)
    }

    public func stop(name: String) async {
        guard await runtime.state(id: name) != nil else { return }
        await teardown(name)
    }

    /// SIGTERM, a grace period, SIGKILL, delete; the bundle and rootfs stay.
    private func teardown(_ name: String) async {
        if let state = await runtime.state(id: name), state.isRunning {
            await runtime.kill(id: name, signal: SIGTERM)
            let deadline = ContinuousClock.now + configuration.stopGrace
            while ContinuousClock.now < deadline {
                if await runtime.state(id: name)?.isRunning != true { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if await runtime.state(id: name)?.isRunning == true {
                await runtime.kill(id: name, signal: SIGKILL)
            }
        }
        await runtime.delete(id: name)
        configuration.cgroups.removeContainerGroup(name)
        configuration.gate?.containerStopped(name)
        await configuration.execGate?.containerStopped(name)
        observer.containerStopped(container: name, generation: generations[name])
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
        try? FileManager.default.removeItem(atPath: bundle(name))
        return !FileManager.default.fileExists(atPath: bundle(name))
    }

    public func isRunning(_ name: String) async -> Bool {
        await runtime.state(id: name)?.isRunning == true
    }

    public func containerExists(_ name: String) async -> Bool {
        if await isRunning(name) { return true }
        return FileManager.default.fileExists(atPath: bundle(name) + "/config.json")
    }

    public func list() async -> [String] {
        var running: [String] = []
        for name in await runtime.list() where await isRunning(name) { running.append(name) }
        return running
    }

    // MARK: Exec

    public func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        guard await isRunning(name) else { throw HostKernelError.notRunning(name) }
        let generation = generations[name]
        exec.report(.reserving, generation: generation)
        let execID = "exec-\(UUID().uuidString.prefix(8))"
        let group = try configuration.cgroups.makeExecGroup(name, execID: execID)
        configuration.gate?.execCgroupCreated(container: name, execID: execID, group: group)
        // Bind the exec's cgroup to its session's subject before anything runs in it, so nothing
        // the session runs goes unattributed. Bounded and fail-open; maintenance execs stay unbound.
        if let attribution = exec.attribution {
            await configuration.execGate?.willStartExec(
                container: name, execID: execID, session: attribution.sessionID)
        }
        exec.report(.dialing, generation: generation)
        let processFile = bundle(name) + "/execs/\(execID).json"
        let pidFile = bundle(name) + "/execs/\(execID).pid"
        try HostKernelBundle.encode(HostKernelBundle.process(exec))
            .write(to: URL(fileURLWithPath: processFile))
        exec.report(.starting, generation: generation)
        let handle: any ProcessHandle
        do {
            handle = try runtime.exec(
                id: name, process: processFile, cgroup: execID, pidFile: pidFile,
                stdin: exec.stdin)
        } catch {
            cleanUp(name, execID: execID, processFile: processFile, pidFile: pidFile)
            throw error
        }
        exec.report(.started, generation: generation)
        // The trace (C3 E1). The host kernel's gate reports the exec itself when there is one.
        observer.execStarted(
            container: name, generation: generation, execID: execID, exec: exec,
            pid: handle.processID, kernelReports: configuration.gate != nil)
        Task.detached { [self] in
            _ = await handle.wait()
            self.cleanUp(name, execID: execID, processFile: processFile, pidFile: pidFile)
        }
        return handle
    }

    private nonisolated func cleanUp(
        _ name: String, execID: String, processFile: String, pidFile: String
    ) {
        try? FileManager.default.removeItem(atPath: processFile)
        try? FileManager.default.removeItem(atPath: pidFile)
        configuration.cgroups.removeExecGroup(name, execID: execID)
        configuration.gate?.execCgroupRemoved(container: name, execID: execID)
    }

    public func runCapturing(
        name: String, argv: [String], env: [String: String], user: WorkspaceUser
    ) async -> (exitCode: Int32, output: String)? {
        guard await isRunning(name) else { return nil }
        guard
            let handle = try? await exec(
                name, .maintenance(argv: argv, env: env, workdir: "/", user: user))
        else { return nil }
        let collector = HostKernelOutputTail(limit: Self.captureLimit)
        async let out: Void = collector.drain(handle.stdoutLines)
        async let err: Void = collector.drain(handle.stderrLines)
        _ = await (out, err)
        let status = await handle.wait()
        return (status, collector.text)
    }

    // MARK: Readouts

    public func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? {
        guard let first = configuration.cgroups.reading(name) else { return nil }
        let start = ContinuousClock.now
        try? await Task.sleep(for: .milliseconds(100))
        guard let second = configuration.cgroups.reading(name) else { return nil }
        let elapsed = ContinuousClock.now - start
        let elapsedMicros = Double(elapsed.components.seconds) * 1_000_000
            + Double(elapsed.components.attoseconds) / 1e12
        let cpus = Double(specs[name]?.cpus ?? ContainerSpec.defaultCPUs)
        var cpu = 0.0
        if let a = first.cpuUsageMicros, let b = second.cpuUsageMicros, b >= a, elapsedMicros > 0 {
            cpu = Double(b - a) / (elapsedMicros * cpus) * 100
        }
        let total = second.memoryMaxBytes
            ?? specs[name].map { UInt64($0.memoryGiB) * HostKernelBundle.gib } ?? 0
        return WorkspaceUsageSample(
            cpuPercent: cpu, memoryUsedBytes: second.memoryCurrentBytes ?? 0,
            memoryTotalBytes: total, ioBytes: second.ioBytes)
    }

    public func currentDownloadProgress() async -> WorkspaceDownloadProgress? { progress }

    /// The control socket is a bind mount, so the probe checks it is visible where the guest
    /// contract says; the in-guest bridge in front of it is the provisioner's.
    public func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe {
        guard let guest = configuration.guestContract?.control?.guestPath,
            specs[name]?.relayedSocket(named: WorkspaceGuestContract.controlSocketName) != nil
        else { return .probeFailed("this container relays no control socket") }
        guard
            let result = await runCapturing(
                name: name, argv: ["test", "-S", guest], env: [:],
                user: WorkspaceUser(uid: 0, gid: 0))
        else { return .probeFailed("container isn't running") }
        return result.exitCode == 0
            ? .responsive : .bridgeUnreachable("the control socket is not visible at \(guest)")
    }

    /// Nothing shared: containers use the host's network or a private loopback-only namespace.
    public func resetNetwork() async {}

    public func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
        let reading = configuration.cgroups.reading(name)
        let sample = reading.flatMap { r in
            r.memoryCurrentBytes.map {
                WorkspaceResourceSample(
                    memoryUsedBytes: $0,
                    memoryTotalBytes: r.memoryMaxBytes
                        ?? specs[name].map { UInt64($0.memoryGiB) * HostKernelBundle.gib } ?? 0)
            }
        }
        return WorkspaceExitDiagnosis(
            running: await isRunning(name), oomKills: reading?.oomKills, sample: sample)
    }

    public func removeDefaultRootfs() async {
        await configuration.rootfs.remove(configuration.defaultImage)
    }

    public func prefetchDefaultImage() async {
        _ = try? await configuration.rootfs.rootfs(for: configuration.defaultImage) { update in
            Task { await self.setProgress(update) }
        }
        progress = nil
    }

    public func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus {
        configuration.rootfs.isCached(configuration.defaultImage) ? .upToDate : .notInstalled
    }

    /// Relayed sockets are bind mounts of host files, which must exist before the container is
    /// created.
    public nonisolated var controlChannelOrder: WorkspaceControlChannelOrder { .bindBeforeStart }

    public func gateTransport(name: String) async -> (any HydrangeaGateTransport)? {
        guard let gate = configuration.gate, let generation = generations[name],
            await isRunning(name)
        else { return nil }
        return HostKernelGateTransport(
            gate: gate, container: name, generationID: "\(name)-\(generation)")
    }

    // MARK: Host maintenance

    public func reconcileDisk(keep: WorkspaceKeepSet) async {
        let root = configuration.stateRoot + "/containers"
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] {
            guard !keep.keeps(name), starting[name] == nil, await !isRunning(name) else { continue }
            await runtime.delete(id: name)
            specs[name] = nil
            try? FileManager.default.removeItem(atPath: root + "/" + name)
        }
    }

    /// The kernel reclaims under each container's `memory.max`; there is no guest balloon to
    /// deflate.
    public func reclaimMemoryNow() async {}

    public func stopAllForRelocation() async {
        for name in await runtime.list() { await stop(name: name) }
    }
}

/// The capped tail of an exec's combined output.
final class HostKernelOutputTail: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let limit: Int

    init(limit: Int) {
        self.limit = limit
    }

    func drain(_ lines: AsyncThrowingStream<Data, Error>) async {
        do {
            for try await line in lines {
                lock.withLock {
                    data.append(line)
                    data.append(0x0A)
                    if data.count > limit { data.removeFirst(data.count - limit) }
                }
            }
        } catch {}
    }

    var text: String {
        lock.withLock { String(decoding: data, as: UTF8.self) }
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
#endif
