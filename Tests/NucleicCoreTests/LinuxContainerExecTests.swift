import Foundation
import Testing

@testable import NucleicCore
#if canImport(Containerization)
// The engine's nested types (`ContainerEngine.ControlPlaneProbe`, `.Configuration`) are declared in
// the SDK target it moved to (C1 W5 move), which a file must import to name them.
import HydrangeaWorkspacesDarwin
#endif

/// Regression coverage for the `linux_container exec` lifecycle. These tests use the real
/// ContainerManager/backend policy over an in-memory mechanism, so they exercise ownership recovery,
/// hard deadlines, Stop reaping, stall alerts, and post-interruption reuse without booting a VM.
@Suite("Linux container exec lifecycle", .serialized)
struct LinuxContainerExecTests {
    private static let session = SessionID(
        rawValue: "BFCF80A0-1111-2222-3333-444444444444")
    private static let otherSession = SessionID(
        rawValue: "DEADBEEF-1111-2222-3333-444444444444")

    @Test func backendReconstructionRestoresOnlyTheSessionsContainers() async throws {
        let engine = ExecTestEngine()
        let manager = ContainerManager(engine: engine)
        let first = await runtime(manager: manager, session: Self.session)
        let name = try await createContainer(first)

        // A replacement provider/backend actor starts with an empty private map. The manager's
        // session-scoped inventory restores the exact spec, so list and exec continue to work.
        let replacement = await runtime(manager: manager, session: Self.session)
        switch await call(replacement, .init(op: "list")) {
        case .ok(_, let names, _): #expect(names == [name])
        default: Issue.record("Expected the reconstructed backend to list the scratch container")
        }

        let completed = ExecTestHandle(exitCode: 0, stdout: "restored")
        await engine.enqueue(completed)
        switch await call(
            replacement, .init(op: "exec", name: name, command: "printf restored")) {
        case .ran(let code, let stdout, _):
            #expect(code == 0)
            #expect(stdout == "restored\n")
        default: Issue.record("Expected exec through the recovered container spec")
        }

        // Recovery is still an ownership boundary, not a global inventory: a different chat cannot
        // see or address the first chat's box.
        let unrelated = await runtime(manager: manager, session: Self.otherSession)
        switch await call(unrelated, .init(op: "list")) {
        case .ok(_, let names, _): #expect(names.isEmpty)
        default: Issue.record("Expected an empty unrelated-session inventory")
        }
    }

    @Test func silentExecHitsTheHardDeadlineAndReapsItsGuestGroup() async throws {
        let engine = ExecTestEngine()
        let manager = ContainerManager(engine: engine)
        let backend = await runtime(
            manager: manager, session: Self.session,
            configuration: .init(containerCommandTimeoutNanos: 50_000_000))
        let name = try await createContainer(backend)
        let hanging = ExecTestHandle()
        await engine.enqueue(hanging)

        switch await call(backend, .init(op: "exec", name: name, command: "never-exits")) {
        case .ran(let code, _, let stderr):
            #expect(code == -1)
            #expect(stderr.contains("execution timeout"))
            #expect(stderr.contains("guest process group was killed"))
        default: Issue.record("Expected a timed-out exec result")
        }
        #expect(hanging.signals.contains(Int32(SIGTERM)))
    }

    @Test func stopReapsExecAndTheNextCallStillRuns() async throws {
        let engine = ExecTestEngine()
        let manager = ContainerManager(engine: engine)
        let backend = await runtime(
            manager: manager, session: Self.session,
            configuration: .init(containerCommandTimeoutNanos: 5_000_000_000))
        let name = try await createContainer(backend)
        let hanging = ExecTestHandle()
        await engine.enqueue(hanging)

        let firstCall = Task {
            await call(backend, .init(op: "exec", name: name, command: "wait-forever"))
        }
        #expect(await eventually { await engine.execCount() == 1 })
        await backend.interruptProcesses()
        _ = await firstCall.value
        #expect(hanging.signals.contains(Int32(SIGTERM)))

        // `interruptPlatformToolProcesses` intentionally does not poison the provider runtime. This
        // is the queued-message/manual-Stop invariant: only the current tool dies; the chat resumes.
        await engine.enqueue(ExecTestHandle(exitCode: 0, stdout: "next-turn"))
        switch await call(backend, .init(op: "exec", name: name, command: "next")) {
        case .ran(let code, let stdout, _):
            #expect(code == 0)
            #expect(stdout == "next-turn\n")
        default: Issue.record("Expected the next container exec to remain usable")
        }
    }

    @Test func confirmedGuestStallSurfacesAKillableContainerAlert() async throws {
        let engine = ExecTestEngine()
        let manager = ContainerManager(engine: engine)
        let events = StallEventLog()
        let config = ClaudeCodeBackend.Configuration(
            containerCommandTimeoutNanos: 5_000_000_000,
            processStallConfig: ProcessStallConfig(
                sampleIntervalNanos: 10_000_000,
                idleThresholdNanos: 5_000_000,
                cpuFractionThreshold: 0.02,
                ioByteThreshold: 1,
                lowCPUSustainNanos: 20_000_000))
        let backend = await runtime(
            manager: manager, session: Self.session, configuration: config,
            eventSink: { kind, _ in events.record(kind) })
        let name = try await createContainer(backend)
        let hanging = ExecTestHandle(stdout: "last completed step", stderr: "partial diagnostic")
        await engine.enqueue(hanging)

        let exec = Task {
            await call(
                backend,
                .init(op: "exec", name: name, command: "node repro.mjs 2>&1 | tail -60"))
        }
        #expect(await eventually { events.liveStall != nil })
        let stall = try #require(events.liveStall)
        #expect(stall.location == "Linux container")
        #expect(stall.label.contains("node repro.mjs"))

        await backend.resolveProcessStall(stallID: stall.id, kill: true)
        switch await exec.value {
        case .ran(let code, let stdout, let stderr):
            #expect(code != 0)
            #expect(stdout.contains("last completed step"))
            #expect(stderr.contains("partial diagnostic"))
            #expect(stderr.contains("likely hung"))
            #expect(stderr.contains("user pressed the hang alert's Kill button"))
            #expect(stderr.contains("Treat this tool call as failed"))
            #expect(stderr.contains("do not automatically retry the same command"))
            #expect(stderr.contains("stuck child, lock, prompt, or buffering pipeline"))
        default:
            Issue.record("Expected the killed container exec to return an explained failure")
        }
        #expect(hanging.signals.contains(Int32(SIGTERM)))
        #expect(events.resolutions.contains("killed"))
    }

    @Test func rejectsOutOfRangeExplicitTimeoutWithoutLaunching() async throws {
        let engine = ExecTestEngine()
        let manager = ContainerManager(engine: engine)
        let backend = await runtime(manager: manager, session: Self.session)
        let name = try await createContainer(backend)

        switch await call(
            backend,
            .init(op: "exec", name: name, command: "true", timeoutMs: 999)) {
        case .denied(let message): #expect(message.contains("timeout_ms must be between"))
        default: Issue.record("Expected timeout validation to reject the call")
        }
        #expect(await engine.execCount() == 0)
    }

    private func runtime(
        manager: ContainerManager,
        session: SessionID,
        configuration: ClaudeCodeBackend.Configuration = .init(),
        eventSink: @escaping @Sendable (AgentEvent.Kind, String?) -> Void = { _, _ in }
    ) async -> NucleicPlatformTools {
        // The container tool lives in `NucleicPlatformTools` (A2 P3), which a nested provider runtime
        // configures the same way: its events go to the sink.
        let tools = NucleicPlatformTools(
            configuration: NucleicPlatformToolConfiguration(configuration),
            processHost: ProcessHost(), containerManager: manager, macVMManager: nil,
            conflictCoordinator: nil, approvals: ApprovalCoordinator(),
            emit: eventSink, cancelRun: {}, shellReport: { _ in })
        await tools.configure(sessionID: session, autoApprove: false, eventSink: eventSink)
        return tools
    }

    /// One folder per test (Swift Testing makes a fresh suite value for each), removed when the test's
    /// suite value is released: every call of a test must see the same worktree, because each
    /// `exec` checks the stored mounts against a fresh selection (section 3.8).
    private let scratchFolder = ScratchFolder()

    private final class ScratchFolder: Sendable {
        let path: String

        init() {
            let fileManager = FileManager.default
            let folder = fileManager.temporaryDirectory
                .appendingPathComponent("linux-container-exec-\(UUID().uuidString)", isDirectory: true)
            try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            path = realpath(folder.path, nil).map { resolved in
                defer { free(resolved) }
                return String(cString: resolved)
            } ?? folder.path
        }

        deinit {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    private func call(
        _ backend: NucleicPlatformTools, _ call: MCPApprovalServer.ContainerToolCall
    ) async -> MCPApprovalServer.ContainerToolReply {
        // A scratch container mounts only roots of its parent session container
        // (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, section 3.8). The parent here mounts
        // the test's one folder, which is also the worktree and the recorded project root; it is
        // not a repository, so no git pointer is checked. The engine never reads the folder.
        let worktree = scratchFolder.path
        let parent = ContainerSpec(
            name: "nucleic-parent", image: "test-image",
            mounts: [ContainerSpec.Mount(host: worktree, container: worktree, readOnly: false)],
            workdir: worktree, env: [:], idleTimeout: 60,
            agentHomeStaging: "", agentHomeWritable: "")
        return await backend.handleLinuxContainerCall(
            call, defaultImage: "test-image", hostWorktree: worktree,
            parentSpec: parent, recordedProjectRoot: worktree)
    }

    private func createContainer(_ backend: NucleicPlatformTools) async throws -> String {
        switch await call(backend, .init(op: "create", name: "build")) {
        case .ok(let name, _, _): return name
        case .denied(let message):
            Issue.record("Container creation was denied: \(message)")
            throw TestFailure.unexpectedReply
        case .ran:
            Issue.record("Container creation returned an exec result")
            throw TestFailure.unexpectedReply
        }
    }

    private func eventually(
        timeoutNanos: UInt64 = 2_000_000_000,
        _ predicate: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds &+ timeoutNanos
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if await predicate() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return await predicate()
    }

    private enum TestFailure: Error { case unexpectedReply }
}

private final class StallEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stalls: [ProcessStallNote] = []

    func record(_ kind: AgentEvent.Kind) {
        guard case .note(let note) = kind, let stall = note.processStall else { return }
        lock.withLock { stalls.append(stall) }
    }

    var liveStall: ProcessStallNote? {
        lock.withLock { stalls.first(where: { $0.resolution == nil }) }
    }

    var resolutions: [String] {
        lock.withLock { stalls.compactMap(\.resolution) }
    }
}

private final class ExecTestHandle: ProcessHandle, @unchecked Sendable {
    let stdoutLines: AsyncThrowingStream<Data, Error>
    let stderrLines: AsyncThrowingStream<Data, Error>
    let processID: Int32 = 42

    private let stdoutContinuation: AsyncThrowingStream<Data, Error>.Continuation
    private let stderrContinuation: AsyncThrowingStream<Data, Error>.Continuation
    private let lock = NSLock()
    private let launchedAt = DispatchTime.now().uptimeNanoseconds
    private var result: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []
    private var deliveredSignals: [Int32] = []

    init(exitCode: Int32? = nil, stdout: String = "", stderr: String = "") {
        (stdoutLines, stdoutContinuation) = AsyncThrowingStream.makeStream()
        (stderrLines, stderrContinuation) = AsyncThrowingStream.makeStream()
        if !stdout.isEmpty { stdoutContinuation.yield(Data(stdout.utf8)) }
        if !stderr.isEmpty { stderrContinuation.yield(Data(stderr.utf8)) }
        if let exitCode { finish(exitCode) }
    }

    var lastActivityNanos: UInt64 { launchedAt }
    var signals: [Int32] { lock.withLock { deliveredSignals } }

    func writeLine(_ data: Data) throws {}
    func closeStdin() {}

    func sendSignal(_ sig: Int32) {
        lock.withLock { deliveredSignals.append(sig) }
        finish(128 + sig)
    }

    func wait() async -> Int32 {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> Int32? in
                if let result { return result }
                waiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    func forceCloseStreams() {
        stdoutContinuation.finish()
        stderrContinuation.finish()
    }

    private func finish(_ code: Int32) {
        let (claimed, continuations) = lock.withLock {
            () -> (Bool, [CheckedContinuation<Int32, Never>]) in
            guard result == nil else { return (false, []) }
            result = code
            let current = waiters
            waiters.removeAll()
            return (true, current)
        }
        guard claimed else { return }
        stdoutContinuation.finish()
        stderrContinuation.finish()
        for continuation in continuations { continuation.resume(returning: code) }
    }
}

private actor ExecTestEngine: SandboxEngine {
    private enum Unexpected: Error { case noHandle }

    private var running: Set<String> = []
    private var handles: [ExecTestHandle] = []
    private var executions = 0

    func enqueue(_ handle: ExecTestHandle) { handles.append(handle) }
    func execCount() -> Int { executions }

    func ensureRunning(_ spec: ContainerSpec) async throws -> (name: String, hostGateway: String) {
        running.insert(spec.name)
        return (spec.name, "192.168.64.1")
    }

    func exec(
        name: String, workdir: String, env: [String: String], argv: [String],
        uid: Int?, gid: Int?, memoryLimitBytes: UInt64?
    ) async throws -> any ProcessHandle {
        executions += 1
        guard !handles.isEmpty else { throw Unexpected.noHandle }
        return handles.removeFirst()
    }

    func runCapturing(
        name: String, argv: [String], env: [String: String], uid: Int, gid: Int
    ) async -> (exitCode: Int32, output: String)? { nil }

    func stop(name: String) async { running.remove(name) }
    func restart(name: String) async -> Bool { running.insert(name); return true }
    func remove(name: String) async -> Bool { running.remove(name); return true }
    func isRunning(_ name: String) async -> Bool { running.contains(name) }
    func containerExists(_ name: String) async -> Bool { running.contains(name) }
    func list() async -> [String] { Array(running) }
    func sampleResourceUsage(name: String) async -> ContainerResourceSample? {
        ContainerResourceSample(
            cpuPercent: 0, memoryUsedBytes: 0, memoryTotalBytes: 1, ioBytes: 0)
    }
    func currentDownloadProgress() async -> ContainerDownloadProgress? { nil }
    func probeControlPlane(name: String) async -> ContainerEngine.ControlPlaneProbe { .responsive }
    func probeDNS(name: String, hostname: String) async -> SandboxDNSProbe { .responsive }
    func resetNetwork() async {}
    func diagnoseKill(name: String) async -> ContainerKillDiagnosis {
        ContainerKillDiagnosis(containerRunning: running.contains(name), oomKills: nil, sample: nil)
    }
    func reconcileDisk(keepNames: Set<String>, keepPrefixes: Set<String>) async {}
    func removeDefaultRootfs() async {}
    func prefetchDefaultImage() async {}
    func checkDefaultImageUpdate() async -> ImageUpdateStatus { .idle }
    func reclaimMemoryNow() async {}
}
