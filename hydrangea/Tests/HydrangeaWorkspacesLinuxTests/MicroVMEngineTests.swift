#if os(Linux)
import Containerization
import ContainerizationExtras
import Foundation
import Glibc
import HydrangeaProtocol
import HydrangeaWorkspaces
@testable import HydrangeaWorkspacesLinux
import Testing

/// Artifacts written locally: each fetch writes a few bytes and returns a digest per reference.
final class FakeArtifactFetcher: MicroVMArtifactFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var _fetches: [String] = []
    var remote: [String: String] = [:]
    var failing: Set<String> = []
    var delay: Duration = .zero
    /// For `.layout`: the files the image's one layer holds.
    var layoutFiles: [String: String] = ["etc/os-release": "ID=fake\n"]

    var fetches: [String] { lock.withLock { _fetches } }

    func fetch(
        _ kind: MicroVMArtifactKind, reference: String, to destination: URL,
        progress: @escaping @Sendable (WorkspaceDownloadProgress) -> Void
    ) async throws -> String {
        lock.withLock { _fetches.append("\(kind.rawValue) \(reference)") }
        if delay > .zero { try await Task.sleep(for: delay) }
        if failing.contains(reference) { throw MicroVMError.artifact("registry said no to \(reference)") }
        progress(WorkspaceDownloadProgress(phase: .image, receivedBytes: 1, totalBytes: 1))
        if kind == .layout {
            try OCILayoutBuilder.write(files: layoutFiles, to: destination.path)
        } else {
            try Data("\(kind.rawValue):\(reference)".utf8).write(to: destination)
        }
        return "sha256:" + String(reference.hashValue.magnitude, radix: 16)
    }

    func remoteDigest(_ reference: String) async throws -> String {
        guard let digest = remote[reference] else { throw MicroVMError.artifact("offline") }
        return digest
    }
}

/// A one-layer OCI image layout, as `ImageStore.save` writes one.
enum OCILayoutBuilder {
    static func write(files: [String: String], to layout: String) throws {
        let fm = FileManager.default
        let staging = layout + ".layer"
        for (path, text) in files {
            let full = staging + "/" + path
            try fm.createDirectory(atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: URL(fileURLWithPath: full))
        }
        try fm.createDirectory(atPath: layout + "/blobs/sha256", withIntermediateDirectories: true)
        let tar = layout + "/layer.tar"
        let result = try HostKernelCommand.run("tar", ["-cf", tar, "-C", staging, "."])
        guard result.status == 0 else { throw MicroVMError.artifact(result.output) }
        try? fm.removeItem(atPath: staging)
        let layerDigest = "11" + String(repeating: "0", count: 62)
        try fm.moveItem(atPath: tar, toPath: layout + "/blobs/sha256/" + layerDigest)
        let manifest = #"{"schemaVersion":2,"layers":[{"digest":"sha256:\#(layerDigest)"}]}"#
        let manifestDigest = "22" + String(repeating: "0", count: 62)
        try Data(manifest.utf8).write(to: URL(fileURLWithPath: layout + "/blobs/sha256/" + manifestDigest))
        let index = #"{"schemaVersion":2,"manifests":[{"digest":"sha256:\#(manifestDigest)","platform":{"architecture":"\#(HostKernelOCILayoutRootfs.hostArchitecture)","os":"linux"}}]}"#
        try Data(index.utf8).write(to: URL(fileURLWithPath: layout + "/index.json"))
    }
}

final class RecordingNetwork: MicroVMNetworkProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var _log: [String] = []
    var log: [String] { lock.withLock { _log } }

    func attach(_ name: String) async throws -> MicroVMNetworkAttachment {
        lock.withLock { _log.append("attach \(name)") }
        return MicroVMNetworkAttachment(
            interface: MicroVMTapInterface(
                tap: "hgtap2", ipv4Address: try CIDRv4("172.31.250.2/24"),
                ipv4Gateway: try IPv4Address("172.31.250.1"), macAddress: MicroVMBridgeNetwork.mac(octet: 2)),
            hostGateway: "172.31.250.1", nameservers: ["172.31.250.1"])
    }
    func detach(_ name: String) async { lock.withLock { _log.append("detach \(name)") } }
    func reset() async { lock.withLock { _log.append("reset") } }
}

struct SeedProvisioner: WorkspaceProvisioner {
    let recipe: String
    func seed(for spec: ContainerSpec) -> WorkspaceSeed {
        WorkspaceSeed(recipe: recipe, script: "echo seeded")
    }
}

final class RecordingGate: WorkspaceExecGate, @unchecked Sendable {
    private let lock = NSLock()
    private var _log: [String] = []
    var log: [String] { lock.withLock { _log } }
    func willStartExec(container name: String, execID: String, session: SessionID) async {
        lock.withLock { _log.append("bind \(name) \(session.rawValue)") }
    }
    func containerStopped(_ name: String) async { lock.withLock { _log.append("stopped \(name)") } }
}

/// A microVM engine over the fake cloud-hypervisor and fake artifacts.
struct MicroVMFixture {
    let directory: ScratchDirectory
    let worktree: ScratchDirectory
    let fake: FakeCloudHypervisor
    let fetcher: FakeArtifactFetcher
    let cache: MicroVMArtifactCache
    let engine: MicroVMContainerEngine
    let gate = RecordingGate()

    static let contract = WorkspaceGuestContract(
        relayedSockets: [.init(name: "control", guestPath: "/run/agent/control.sock", bridgePort: 8123)],
        controlBridgeGuestPath: "/opt/agent/bridge.js", vmAgentPort: 2035)

    init(
        network: (any MicroVMNetworkProvider)? = nil, provisioner: (any WorkspaceProvisioner)? = nil,
        hypervisorUnavailable: Bool = false, binaries: CloudHypervisorBinaries? = nil
    ) async throws {
        directory = try ScratchDirectory("mvm")
        worktree = try ScratchDirectory("wt")
        try Data("hello".utf8).write(to: URL(fileURLWithPath: worktree.path + "/README"))
        fake = try await FakeCloudHypervisor(directory: directory.path)
        fake.hypervisorUnavailable = hypervisorUnavailable
        fetcher = FakeArtifactFetcher()
        cache = MicroVMArtifactCache(root: directory.path + "/artifacts", fetcher: fetcher)
        engine = MicroVMContainerEngine(
            configuration: .init(
                stateRoot: directory.path + "/state", runRoot: directory.path + "/run", artifacts: cache,
                kernelReference: "ghcr.io/example/kernel:1", initfsReference: "ghcr.io/example/vminit:1",
                defaultImage: "ghcr.io/example/agent:1", launcher: fake, binaries: binaries,
                virtioFSSandbox: .privileged, network: network, guestContract: Self.contract,
                provisioner: provisioner, execGate: gate, agentTimeout: .seconds(5)))
    }

    func spec(name: String = "box1", sockets: [ContainerSpec.RelayedSocket] = []) -> ContainerSpec {
        ContainerSpec(
            name: name, image: "ghcr.io/example/agent:1",
            mounts: [.init(host: worktree.path, container: worktree.path, readOnly: false)],
            workdir: worktree.path, env: [:], idleTimeout: 60, agentHomeStaging: "/s",
            agentHomeWritable: "/h", cpus: 2, memoryGiB: 3, relayedSockets: sockets)
    }
}

func collect(_ stream: AsyncThrowingStream<Data, Error>) async -> [String] {
    var lines: [String] = []
    do {
        for try await line in stream { lines.append(String(decoding: line, as: UTF8.self)) }
    } catch {}
    return lines
}

@Suite("The microVM engine over a fake cloud-hypervisor", .serialized)
struct MicroVMEngineTests {
    @Test("start boots one VM: the vm.create body, the shares, the guest setup, then stop and remove")
    func lifecycle() async throws {
        let f = try await MicroVMFixture()
        let started = try await f.engine.ensureRunning(f.spec())
        #expect(started.name == "box1")
        #expect(started.hostGateway == nil)
        #expect(await f.engine.isRunning("box1"))
        #expect(await f.engine.list() == ["box1"])
        #expect(f.fake.calls.prefix(5) == [
            "launch virtiofsd", "launch vmm", "GET vmm.ping", "PUT vm.create", "PUT vm.boot",
        ])
        #expect(f.fetcher.fetches.sorted() == [
            "initfs ghcr.io/example/vminit:1", "kernel ghcr.io/example/kernel:1",
            "rootfs ghcr.io/example/agent:1",
        ])

        let config = try #require(f.fake.configs.last)
        #expect(config.payload.kernel == f.cache.artifactPath(.kernel, "ghcr.io/example/kernel:1"))
        for argument in ["console=hvc0", "lockdown=integrity", "init=/sbin/vminitd", "rootfstype=ext4", "root=/dev/vda"] {
            #expect(config.payload.cmdline.split(separator: " ").contains(Substring(argument)))
        }
        // The container's 2 CPUs and 3 GiB plus LinuxContainer's one-CPU, 128 MiB overhead.
        #expect(config.cpus == .init(bootVCPUs: 3, maxVCPUs: 3))
        #expect(config.memory == .init(size: (3 << 30) + (128 << 20), shared: true))
        let disks = try #require(config.disks)
        #expect(disks.count == 2)
        #expect(disks[0] == .init(path: f.cache.artifactPath(.initfs, "ghcr.io/example/vminit:1"), readonly: true, id: "initfs"))
        #expect(disks[1].path == f.directory.path + "/state/containers/box1/rootfs.ext4")
        #expect(disks[1].readonly == false)
        #expect(config.fs?.map(\.tag) == ["virtiofs"])
        #expect(config.vsock?.cid == 3)
        #expect(config.balloon?.freePageReporting == true)
        #expect(config.net == nil)
        #expect(config.serial == .off)

        let plan = try #require(f.fake.plans.last)
        let tag = try Containerization.Mount.share(source: f.worktree.path, destination: f.worktree.path).tagHash
        #expect(plan.shares == [VirtioFSShare(source: f.worktree.path, name: tag, readOnly: false)])
        #expect(plan.socket == config.fs?.first?.socket)

        let guest = f.fake.vminitd.calls
        #expect(guest.contains("mount virtiofs virtiofs /run/virtiofs"))
        #expect(guest.contains("mount ext4 /dev/vdb /run/container/box1/rootfs"))
        #expect(guest.contains("createProcess box1"))
        #expect(guest.contains("startProcess box1"))
        let initProcess = try #require(f.fake.vminitd.process("box1"))
        #expect(initProcess.arguments.first == "/bin/sh")

        // Same spec again: the running VM, nothing relaunched.
        let again = try await f.engine.ensureRunning(f.spec())
        #expect(again.generation == started.generation)
        #expect(f.fake.calls.filter { $0 == "launch vmm" }.count == 1)

        await f.engine.stop(name: "box1")
        #expect(await !f.engine.isRunning("box1"))
        #expect(f.fake.calls.contains("PUT vm.shutdown"))
        #expect(f.fake.calls.contains("PUT vmm.shutdown"))
        #expect(f.fake.vminitd.calls.contains("kill -1 9"))
        #expect(await f.engine.containerExists("box1"))
        #expect(f.gate.log.contains("stopped box1"))

        // A restart is a new VM generation on the kept clone.
        let restarted = try await f.engine.ensureRunning(f.spec())
        #expect(restarted.generation != started.generation)
        #expect(f.fetcher.fetches.count == 3)
        #expect(await f.engine.remove(name: "box1"))
        #expect(await !f.engine.containerExists("box1"))
    }

    @Test("execs run through the vendored client: stdout, stderr, exit codes, stdin, privilege, phases")
    func exec() async throws {
        let f = try await MicroVMFixture()
        _ = try await f.engine.ensureRunning(f.spec())

        let phases = PhaseLog()
        var echo = WorkspaceExec.maintenance(argv: ["echo", "hello", "microvm"], env: [:], workdir: "/", user: nil)
        echo.onPhase = { phases.append($0) }
        let handle = try await f.engine.exec("box1", echo)
        async let out = collect(handle.stdoutLines)
        async let err = collect(handle.stderrLines)
        #expect(await handle.wait() == 0)
        #expect(await out == ["hello microvm"])
        #expect(await err == [])
        #expect(phases.values == [.reserving, .dialing, .starting, .started])

        let failing = try await f.engine.exec(
            "box1", .maintenance(argv: ["fail", "3"], env: [:], workdir: "/", user: nil))
        async let failOut = collect(failing.stderrLines)
        _ = await collect(failing.stdoutLines)
        #expect(await failing.wait() == 3)
        #expect(await failOut == ["boom"])

        let cat = try await f.engine.exec(
            "box1", .maintenance(argv: ["cat"], env: [:], workdir: "/", user: WorkspaceUser(uid: 1000, gid: 1000)))
        try cat.writeLine(Data(#"{"type":"user"}"#.utf8))
        cat.closeStdin()
        async let catOut = collect(cat.stdoutLines)
        _ = await collect(cat.stderrLines)
        #expect(await cat.wait() == 0)
        #expect(await catOut == [#"{"type":"user"}"#])

        let capture = try #require(await f.engine.runCapturing(
            name: "box1", argv: ["whoami"], env: [:], user: WorkspaceUser(uid: 1000, gid: 1000)))
        #expect(capture.exitCode == 0)
        #expect(capture.output == "uid=1000")
        #expect(await f.engine.runCapturing(name: "nope", argv: ["echo"], env: [:], user: WorkspaceUser(uid: 0, gid: 0)) == nil)
        await f.engine.stop(name: "box1")
    }

    @Test("a non-root exec gets no capabilities and noNewPrivileges")
    func execPrivilege() async throws {
        let f = try await MicroVMFixture()
        _ = try await f.engine.ensureRunning(f.spec())
        let before = Set(f.fake.vminitd.processIDs)
        let handle = try await f.engine.exec(
            "box1", .maintenance(argv: ["sleep"], env: [:], workdir: "/", user: WorkspaceUser(uid: 501, gid: 20)))
        let id = try #require(Set(f.fake.vminitd.processIDs).subtracting(before).first)
        let process = try #require(f.fake.vminitd.process(id))
        #expect(process.user == 501)
        #expect(process.noNewPrivileges)
        #expect(process.effectiveCapabilities.isEmpty)
        _ = await handle.wait()

        let rootBefore = Set(f.fake.vminitd.processIDs)
        let root = try await f.engine.exec("box1", .maintenance(argv: ["sleep"], env: [:], workdir: "/", user: nil))
        let rootID = try #require(Set(f.fake.vminitd.processIDs).subtracting(rootBefore).first)
        let rootProcess = try #require(f.fake.vminitd.process(rootID))
        #expect(!rootProcess.noNewPrivileges)
        #expect(!rootProcess.effectiveCapabilities.isEmpty)
        _ = await root.wait()
        await f.engine.stop(name: "box1")
    }

    @Test("an attributed exec is bound through the exec gate before the guest creates it")
    func execGate() async throws {
        let f = try await MicroVMFixture()
        _ = try await f.engine.ensureRunning(f.spec())
        var exec = WorkspaceExec.maintenance(argv: ["echo", "x"], env: [:], workdir: "/", user: nil)
        exec.attribution = WorkspaceExecAttribution(sessionID: SessionID(rawValue: "s-1"), spawnAttemptID: nil)
        let handle = try await f.engine.exec("box1", exec)
        _ = await collect(handle.stdoutLines)
        _ = await handle.wait()
        #expect(f.gate.log == ["bind box1 s-1"])
        await f.engine.stop(name: "box1")
    }

    @Test("the gate transport drives the vendored gate RPCs of the current generation")
    func gateTransport() async throws {
        let f = try await MicroVMFixture()
        let started = try await f.engine.ensureRunning(f.spec())
        let transport = try #require(await f.engine.gateTransport(name: "box1"))
        #expect(transport.generationID == "box1-\(started.generation)")
        #expect(await f.engine.gateTransport(name: "other") == nil)

        let plan = HydrangeaGatePlan(
            mode: .observe, roots: [f.worktree.path],
            rules: [.init(subjectID: 7, read: true, write: false, enforce: false, path: f.worktree.path)],
            bindings: [.init(containerID: "box1", execID: "exec-1", subjectID: 7)])
        let result = try await transport.apply(plan)
        #expect(result.supported)
        #expect(result.registeredSubjects == 1)
        #expect(result.mode == "observe")
        let pushed = try #require(f.fake.vminitd.policies.last)
        #expect(pushed.mode == "observe")
        #expect(pushed.roots == [f.worktree.path])
        #expect(pushed.rules.map { $0.subjectID } == [7])
        #expect(pushed.bindings.map { $0.execID } == ["exec-1"])

        let batches = EventBatches()
        try await transport.events { batch in batches.append(batch) }
        let event = try #require(batches.values.first?.first)
        #expect(event.kind == .write)
        #expect(event.action == .wouldDeny)
        #expect(event.path == "/etc/forbidden")
        #expect(event.cgroupID == 42)

        await f.engine.stop(name: "box1")
        #expect(await f.engine.gateTransport(name: "box1") == nil)
    }

    @Test("a relayed control socket crosses hybrid vsock: the guest's connection reaches the host socket")
    func relayedSocket() async throws {
        let f = try await MicroVMFixture()
        let received = ReceivedBytes()
        let hostSocket = f.directory.path + "/control.sock"
        let server = try FakeUnixServer(path: hostSocket) { fd in
            if let data = try? UnixSocket.readSome(fd) { received.append(data) }
            close(fd)
        }
        defer { server.stop() }
        _ = try await f.engine.ensureRunning(
            f.spec(sockets: [.init(name: "control", hostPath: hostSocket)]))
        // LinuxContainer stages the guest socket under /run/sockets and binds it at the contract's
        // path when the init starts.
        let relay = try #require(f.fake.vminitd.relays.first)
        #expect(f.fake.vminitd.relays.count == 1)
        #expect(relay.guestPath.hasPrefix("/run/sockets/"))
        let initProcess = try #require(f.fake.vminitd.process("box1"))
        #expect(initProcess.arguments.last?.contains("HYDRANGEAOS_BRIDGE=1") == true)
        #expect(initProcess.mountDestinations.contains("/run/agent/control.sock"))
        // The worktree is bound at its identical path.
        #expect(initProcess.mountDestinations.contains(f.worktree.path))

        // The guest side of the relay: a connection to host vsock `port` (`<device>_<port>`).
        let fd = f.fake.vminitd.dialHost(port: relay.port)
        #expect(fd >= 0)
        try UnixSocket.writeAll(fd, Data("ping".utf8))
        let deadline = ContinuousClock.now + .seconds(5)
        while received.text.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        close(fd)
        #expect(received.text == "ping")
        await f.engine.stop(name: "box1")
        #expect(f.fake.vminitd.calls.contains("stopVsockProxy"))
    }

    @Test("the network provider's TAP and addresses reach vm.create and the guest; stop detaches")
    func network() async throws {
        let network = RecordingNetwork()
        let f = try await MicroVMFixture(network: network)
        let started = try await f.engine.ensureRunning(f.spec())
        #expect(started.hostGateway == "172.31.250.1")
        let net = try #require(f.fake.configs.last?.net?.first)
        #expect(net.tap == "hgtap2")
        #expect(net.mac == MicroVMBridgeNetwork.mac(octet: 2).description)
        #expect(f.fake.vminitd.calls.contains("ipAddrAdd eth0 172.31.250.2/24"))
        #expect(f.fake.vminitd.calls.contains("configureDns 172.31.250.1"))
        await f.engine.stop(name: "box1")
        await f.engine.resetNetwork()
        #expect(network.log == ["attach box1", "detach box1", "reset"])
    }

    @Test("readouts come from the guest's statistics")
    func readouts() async throws {
        let f = try await MicroVMFixture()
        _ = try await f.engine.ensureRunning(f.spec())
        let sample = try #require(await f.engine.sampleResourceUsage(name: "box1"))
        #expect(sample.memoryUsedBytes == 100 << 20)
        #expect(sample.memoryTotalBytes == 1 << 30)
        #expect(sample.cpuPercent > 0)
        let diagnosis = await f.engine.diagnoseKill(name: "box1")
        #expect(diagnosis.running)
        #expect(diagnosis.oomKills == 2)
        await f.engine.stop(name: "box1")
        #expect(await f.engine.diagnoseKill(name: "box1").running == false)
    }

    @Test("the seed runs on a fresh clone and again only when its recipe changes")
    func seed() async throws {
        let f = try await MicroVMFixture(provisioner: SeedProvisioner(recipe: "v1"))
        _ = try await f.engine.ensureRunning(f.spec())
        func seedRuns() -> Int {
            f.fake.vminitd.calls.filter { $0.hasPrefix("startProcess exec-") }.count
        }
        #expect(seedRuns() == 1)
        _ = await f.engine.restart(name: "box1")
        #expect(seedRuns() == 1)
        await f.engine.stop(name: "box1")
    }

    @Test("no KVM: cloud-hypervisor's own exit becomes an actionable error and nothing is left running")
    func hypervisorUnavailable() async throws {
        let f = try await MicroVMFixture(hypervisorUnavailable: true)
        await #expect(throws: MicroVMError.self) { try await f.engine.ensureRunning(f.spec()) }
        do {
            _ = try await f.engine.ensureRunning(f.spec())
        } catch let error as MicroVMError {
            guard case .hypervisorUnavailable(let log) = error else {
                Issue.record("expected hypervisorUnavailable, got \(error)")
                return
            }
            #expect(log.contains("no supported hypervisor"))
            #expect(error.description.contains("kvm group"))
        }
        #expect(await !f.engine.isRunning("box1"))
        #expect(!FileManager.default.fileExists(atPath: try #require(f.fake.plans.last).socket))
    }

    @Test("the profile offers the container classes as linux.cloudHypervisor, or says what is missing")
    func probe() async throws {
        let f = try await MicroVMFixture()
        let profile = await f.engine.probe()
        #expect(Set(profile.offers.map { $0.workspaceClass }) == Set(WorkspaceClass.allCases.filter { $0.isContainer }))
        #expect(profile.offers.allSatisfy { $0.engine == .linuxCloudHypervisor && $0.coverage == .containerWithShell })

        let missing = try await MicroVMFixture(binaries: CloudHypervisorBinaries(cloudHypervisor: "/nonexistent/cloud-hypervisor"))
        let none = await missing.engine.probe()
        #expect(none.offers.isEmpty)
        #expect(none.unavailable[.sessionContainer]?.contains("cloud-hypervisor is not installed") == true)
    }
}

final class PhaseLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [WorkspaceExecPhase] = []
    var values: [WorkspaceExecPhase] { lock.withLock { _values } }
    func append(_ phase: WorkspaceExecPhase) { lock.withLock { _values.append(phase) } }
}

final class EventBatches: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [[HydrangeaGateRawEvent]] = []
    var values: [[HydrangeaGateRawEvent]] { lock.withLock { _values } }
    func append(_ batch: [HydrangeaGateRawEvent]) { lock.withLock { _values.append(batch) } }
}

final class ReceivedBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
    func append(_ more: Data) { lock.withLock { data.append(more) } }
}
#endif
