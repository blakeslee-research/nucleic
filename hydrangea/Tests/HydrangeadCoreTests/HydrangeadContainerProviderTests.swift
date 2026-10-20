import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import HydrangeadControl
import Testing

@testable import HydrangeadCore

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// A container engine that records what the provider asks of it and checks the relayed sockets
/// exist when it is asked to start.
actor RecordingContainerEngine: ContainerWorkspaceEngine {
    nonisolated let kind: WorkspaceEngineKind = .linuxHostKernel
    nonisolated let controlChannelOrder: WorkspaceControlChannelOrder
    private(set) var events: [String] = []
    private(set) var running: Set<String> = []
    private var generation: UInt64 = 0

    init(order: WorkspaceControlChannelOrder = .bindBeforeStart) {
        controlChannelOrder = order
    }

    func setRunning(_ name: String, _ value: Bool) {
        if value { running.insert(name) } else { running.remove(name) }
    }

    func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
    func reconcileDisk(keep: WorkspaceKeepSet) async {}
    func reclaimMemoryNow() async {}
    func stopAllForRelocation() async {}

    func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        let missing = spec.relayedSockets.filter { access($0.hostPath, F_OK) != 0 }.map(\.name)
        events.append("start \(spec.name) missing=\(missing.sorted())")
        if running.contains(spec.name) { return WorkspaceStarted(name: spec.name, hostGateway: nil, generation: generation) }
        running.insert(spec.name)
        generation += 1
        return WorkspaceStarted(name: spec.name, hostGateway: nil, generation: generation)
    }

    func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        events.append("exec \(name) \(exec.argv.joined(separator: " "))")
        return QuietHandle()
    }

    func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
        async -> (exitCode: Int32, output: String)?
    { nil }

    func stop(name: String) async {
        events.append("stop \(name)")
        running.remove(name)
    }

    func restart(name: String) async -> Bool { false }
    func remove(name: String) async -> Bool { false }
    func isRunning(_ name: String) async -> Bool { running.contains(name) }
    func containerExists(_ name: String) async -> Bool { running.contains(name) }
    func list() async -> [String] { running.sorted() }
    func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? { nil }
    func currentDownloadProgress() async -> WorkspaceDownloadProgress? { nil }
    func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe { .probeFailed("fake") }
    func resetNetwork() async {}
    func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
        WorkspaceExitDiagnosis(running: running.contains(name), oomKills: nil, sample: nil)
    }
    func removeDefaultRootfs() async {}
    func prefetchDefaultImage() async {}
    func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus { .upToDate }
}

struct QuietHandle: ProcessHandle {
    var stdoutLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var stderrLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
    var processID: Int32 { 1 }
    func writeLine(_ data: Data) throws {}
    func closeStdin() {}
    func sendSignal(_ sig: Int32) {}
    func wait() async -> Int32 { 0 }
}

/// A binder that "listens" by creating a file at the channel's path, and records the order of
/// its calls against the engine's.
final class FileCreatingBinder: WorkspaceEndpointBinder, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var bound: [String] = []

    func bind(_ endpoint: WorkspaceEndpointRef, to channel: WorkspaceControlChannel) async throws
        -> WorkspaceControlChannel
    {
        guard case .unixSocket(let path) = channel else { return channel }
        // Make the new file before the old one goes (a rename over it), so the two never share an
        // inode number the way delete-then-create may.
        let staging = path + ".new"
        FileManager.default.createFile(atPath: staging, contents: nil)
        rename(staging, path)
        lock.withLock { bound.append(path) }
        return channel
    }

    func isListening(_ endpoint: WorkspaceEndpointRef, on channel: WorkspaceControlChannel) async -> Bool {
        guard case .unixSocket(let path) = channel else { return false }
        return access(path, F_OK) == 0
    }
}

final class RecordingGate: ContainerGateAttachment, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var started: [String] = []

    func containerStarted(_ spec: ContainerSpec, physicalName: String) async {
        lock.withLock { started.append(physicalName) }
    }
}

@Suite(.serialized) struct HydrangeadContainerProviderTests {
    let session = SessionID(rawValue: "AAAAAAAA-1111-0000-0000-000000000001")

    static func spec(
        _ name: String, in root: String, sockets: [String] = ["control", "proxy"],
        idleTimeout: TimeInterval = 60
    ) -> ContainerSpec {
        ContainerSpec(
            name: name, image: "img", mounts: [], workdir: "/", env: [:], idleTimeout: idleTimeout,
            agentHomeStaging: "/s", agentHomeWritable: "/h",
            relayedSockets: sockets.map { .init(name: $0, hostPath: "\(root)/\(name)-\($0).sock") })
    }

    static func root() throws -> String {
        let root = "/tmp/hydp-\(UUID().uuidString.prefix(8).lowercased())"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return root
    }

    func binding(_ binder: any WorkspaceEndpointBinder) -> WorkspaceEndpointBinding {
        WorkspaceEndpointBinding(binder: binder, endpoint: WorkspaceEndpointRef(token: "t"))
    }

    @Test("bind-before-start: the control socket is bound first and every relayed file exists at start")
    func socketsExistBeforeStart() async throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let engine = RecordingContainerEngine(order: .bindBeforeStart)
        let gate = RecordingGate()
        let binder = FileCreatingBinder()
        let provider = HydrangeadContainerExecProvider(engine: engine, gateAttachment: gate)
        let spec = Self.spec("c1", in: root)

        let acquired = try await provider.acquire(
            .container(spec), for: session, ownerGeneration: nil, endpoint: binding(binder))
        #expect(acquired.hostShellSocketPath == "\(root)/c1-control.sock")
        #expect(binder.bound == ["\(root)/c1-control.sock"])
        // The proxy socket nothing serves is an empty file, the control socket the binder's.
        #expect(access("\(root)/c1-proxy.sock", F_OK) == 0)
        #expect(await engine.events == ["start c1 missing=[]"])
        #expect(gate.started == ["c1"])
        #expect(acquired.lease.physicalName == "c1")
        #expect(acquired.lease.generation == 1)
        #expect(await provider.holdCount("c1") == 1)
    }

    @Test("an engine that relays after start is brought up first, then bound (the SDK order)")
    func relayAfterStart() async throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let engine = RecordingContainerEngine(order: .relayAfterStart)
        let binder = FileCreatingBinder()
        let provider = HydrangeadContainerExecProvider(engine: engine)
        let spec = Self.spec("c2", in: root, sockets: ["control"])

        let acquired = try await provider.acquire(
            .container(spec), for: session, ownerGeneration: nil, endpoint: binding(binder))
        #expect(acquired.hostShellSocketPath == "\(root)/c2-control.sock")
        // The provider still makes the file exist (a relaying engine may bind-mount too), then the
        // SDK's bind replaces it.
        #expect(await engine.events == ["start c2 missing=[]"])
        #expect(binder.bound == ["\(root)/c2-control.sock"])
    }

    @Test("a spec with no control socket is refused when an endpoint is to be bound")
    func noControlSocket() async throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let provider = HydrangeadContainerExecProvider(engine: RecordingContainerEngine())
        let spec = Self.spec("c3", in: root, sockets: ["proxy"])
        await #expect(throws: WorkspaceExecError.noControlSocket(workspace: "c3")) {
            _ = try await provider.acquire(
                .container(spec), for: session, ownerGeneration: nil,
                endpoint: binding(FileCreatingBinder()))
        }
        let vm = VMSpec(
            name: "v", guestOS: .linux, cpus: 1, memoryGiB: 1, idleTimeout: 60, guestUser: "u")
        await #expect(throws: WorkspaceExecError.unsupportedSpec(vm.workspaceClass)) {
            _ = try await provider.acquire(
                .vm(vm), for: session, ownerGeneration: nil, kind: .run)
        }
    }

    @Test("a socket that came back as a new inode restarts the idle container, an unchanged one does not")
    func staleMount() async throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let engine = RecordingContainerEngine()
        let binder = FileCreatingBinder()
        let provider = HydrangeadContainerExecProvider(engine: engine)
        let spec = Self.spec("c4", in: root, sockets: ["control"])

        let first = try await provider.acquire(
            .container(spec), for: session, ownerGeneration: nil, endpoint: binding(binder))
        await provider.release(first.lease)
        // The next turn binds the same path again; the listener is a new file (a new inode) unless
        // the first never went away.
        let kept = try await provider.acquire(
            .container(spec), for: session, ownerGeneration: nil, kind: .run)
        await provider.release(kept)
        #expect(await engine.events == ["start c4 missing=[]", "start c4 missing=[]"])

        let second = try await provider.acquire(
            .container(spec), for: session, ownerGeneration: nil, endpoint: binding(binder))
        #expect(
            await engine.events
                == ["start c4 missing=[]", "start c4 missing=[]", "stop c4", "start c4 missing=[]"])
        #expect(second.lease.generation == 2)
        // While held, a second turn's lease reuses the container: the socket is the same file.
        _ = try await provider.acquire(
            .container(spec), for: session, ownerGeneration: nil, kind: .run)
        #expect(await engine.events.filter { $0 == "stop c4" }.count == 1)
    }

    @Test("the last release starts the idle timer; a new hold cancels it")
    func idleStop() async throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let engine = RecordingContainerEngine()
        let provider = HydrangeadContainerExecProvider(engine: engine)
        let spec = Self.spec("c5", in: root, sockets: [], idleTimeout: 0.15)

        let first = try await provider.acquire(
            .container(spec), for: session, ownerGeneration: nil, kind: .run)
        await provider.release(first)
        let second = try await provider.acquire(
            .container(spec), for: session, ownerGeneration: nil, kind: .run)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await engine.isRunning("c5"))
        await provider.release(second)
        #expect(
            await HydrangeadDaemonTests.eventually { await !engine.isRunning("c5") })
        #expect(await engine.events.contains("stop c5"))
    }

    @Test("exec needs a held lease; an attached run hears when its container goes away")
    func execAndLoss() async throws {
        let root = try Self.root()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let engine = RecordingContainerEngine()
        let provider = HydrangeadContainerExecProvider(engine: engine, pollInterval: .milliseconds(10))
        let spec = Self.spec("c6", in: root, sockets: [])

        let lease = try await provider.acquire(
            .container(spec), for: session, ownerGeneration: nil, kind: .run)
        let process = WorkspaceExec(
            argv: ["id"], workdir: "/", user: nil, stdin: .closed,
            attribution: .init(sessionID: session))
        _ = try await provider.exec(process, in: lease)
        #expect(await engine.events.last == "exec c6 id")

        let lost = LostFlag()
        let attachment = try #require(await provider.attach(lease) { lost.set() })
        await engine.setRunning("c6", false)
        #expect(await HydrangeadDaemonTests.eventually { lost.value })
        await provider.detach(attachment)

        await provider.release(lease)
        await #expect(throws: WorkspaceExecError.unknownLease) {
            _ = try await provider.exec(process, in: lease)
        }
        #expect(await provider.attach(lease) {} == nil)
        let diagnosis = await provider.diagnoseExit(
            of: WorkspaceID(name: "c6", workspaceClass: .sessionContainer))
        #expect(diagnosis?.running == false)
    }
}

final class LostFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.withLock { flag = true } }
    var value: Bool { lock.withLock { flag } }
}

@Suite(.serialized) struct HydrangeadUnavailableCapTests {
    @Test("past sessions.maxUnavailable the oldest unavailable records are reaped; leased sessions are not")
    func cap() async throws {
        var (configuration, root) = HydrangeadDaemonTests.temporaryConfiguration()
        configuration.sessions.maxUnavailable = 3
        defer { try? FileManager.default.removeItem(atPath: root) }
        // Plugins linked without constructors: every backend is absent, which is what the cap is for.
        let daemon = HydrangeadDaemon(
            configuration: configuration, plugins: HydrangeadPluginRegistry())
        _ = try await daemon.leaseForClient(session: SessionID(rawValue: "L-1"), backend: .codex)
        for index in 1...5 {
            let request = ControlSessionStart(
                sessionID: SessionID(rawValue: "S-\(index)"), backend: .claudeCode)
            await #expect(throws: ControlError.self) {
                _ = try await daemon.sessionController.start(request)
            }
        }
        let listed = await daemon.sessionController.list()
        let unavailable = listed.filter { $0.state == .unavailable }.map(\.sessionID.rawValue)
        #expect(unavailable == ["S-3", "S-4", "S-5"])
        #expect(listed.contains { $0.sessionID.rawValue == "L-1" && $0.state == .leased })
        #expect(await daemon.sessionController.reapedUnavailable == 2)
        // A reaped record is gone, as a stopped one is; a kept one still answers notInstalled.
        await #expect(throws: ControlError.self) {
            try await daemon.sessionController.send(
                SessionID(rawValue: "S-1"), AgentInput(text: "hi"))
        }
        do {
            try await daemon.sessionController.send(SessionID(rawValue: "S-1"), AgentInput(text: "hi"))
        } catch let error as ControlError {
            #expect(error.code == .unknownSession)
        }
        do {
            try await daemon.sessionController.send(SessionID(rawValue: "S-5"), AgentInput(text: "hi"))
        } catch let error as ControlError {
            #expect(error.code == .notInstalled)
        }
        await daemon.toolServer.stop()
    }

    @Test("a cap of zero keeps none, and the default is 32")
    func zeroAndDefault() async throws {
        #expect(HydrangeadConfiguration().sessions.maxUnavailable == 32)
        var (configuration, root) = HydrangeadDaemonTests.temporaryConfiguration()
        configuration.sessions.maxUnavailable = 0
        defer { try? FileManager.default.removeItem(atPath: root) }
        let daemon = HydrangeadDaemon(
            configuration: configuration, plugins: HydrangeadPluginRegistry())
        await #expect(throws: ControlError.self) {
            _ = try await daemon.sessionController.start(
                ControlSessionStart(sessionID: SessionID(rawValue: "S-0"), backend: .grok))
        }
        #expect(await daemon.sessionController.list().isEmpty)
        await daemon.toolServer.stop()
    }
}

@Suite(.serialized) struct HydrangeadHostLauncherTests {
    @Test("a child that leaves a daemon behind does not hang its exit")
    func inheritedStdioDoesNotHangExit() async throws {
        let launcher = HydrangeadHostLauncher()
        // The background job keeps no descriptor of ours (stdout and stderr are redirected, and the
        // child holds only stdio), and outlives its parent shell.
        let handle = try await launcher.launch(
            ProcessSpec(
                executable: "/bin/sh",
                args: ["-c", "sleep 3 >/dev/null 2>&1 & echo started; exit 7"], cwd: "",
                env: [:], stdinMode: .closed))
        let status = await withTaskGroup(of: Int32?.self) { group in
            group.addTask { await handle.wait() }
            group.addTask {
                try? await Task.sleep(for: .seconds(2))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        #expect(status == 7)
        var lines: [String] = []
        for try await line in handle.stdoutLines.prefix(1) { lines.append(String(decoding: line, as: UTF8.self)) }
        #expect(lines == ["started"])
    }

    @Test("the working directory and exactly the given environment reach the child")
    func cwdAndEnvironment() async throws {
        let launcher = HydrangeadHostLauncher(baseEnvironment: ["PATH": "/usr/bin:/bin", "KEEP": "base"])
        let handle = try await launcher.launch(
            ProcessSpec(
                executable: "/bin/sh", args: ["-c", "pwd; echo $KEEP-$ADDED-$DROP"], cwd: "/tmp",
                env: ["ADDED": "spec", "DROP": "x"], stdinMode: .closed,
                removeFromEnvironment: ["DROP"]))
        var lines: [String] = []
        for try await line in handle.stdoutLines { lines.append(String(decoding: line, as: UTF8.self)) }
        #expect(await handle.wait() == 0)
        #expect(lines.count == 2)
        #expect(lines.first.map { $0 == "/tmp" || $0.hasSuffix("/tmp") } == true)
        #expect(lines.last == "base-spec-")
    }

    @Test("a missing executable fails to launch, and a signaled child reports the signal number")
    func failuresAndSignals() async throws {
        let launcher = HydrangeadHostLauncher()
        await #expect(throws: (any Error).self) {
            _ = try await launcher.launch(
                ProcessSpec(
                    executable: "/no/such/binary", args: [], cwd: "", env: [:], stdinMode: .closed))
        }
        let handle = try await launcher.launch(
            ProcessSpec(executable: "/bin/sleep", args: ["30"], cwd: "", env: [:], stdinMode: .pipe))
        handle.sendSignal(SIGKILL)
        #expect(await handle.wait() == SIGKILL)
        handle.closeStdin()
    }
}
