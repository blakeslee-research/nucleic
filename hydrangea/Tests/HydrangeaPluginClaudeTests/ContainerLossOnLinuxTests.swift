import Foundation
import Testing

import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport

@testable import HydrangeaPluginClaude

#if !os(Windows)
/// A containerized Claude run registers with its workspace on every platform (it used to only on
/// macOS), so a container the host loses under it ends the run with a retryable error instead of
/// leaving it parked on a dead process. The workspace port here is a stub: no process, no engine.
@Suite struct ContainerLossOnLinuxTests {
    private let session = SessionID(rawValue: "claude-container-loss")

    /// The agent process of the run: it stays up until it is signalled or its streams are closed.
    final class StayingHandle: ProcessHandle, @unchecked Sendable {
        let stdoutLines: AsyncThrowingStream<Data, Error>
        let stderrLines: AsyncThrowingStream<Data, Error>
        private let stdout: AsyncThrowingStream<Data, Error>.Continuation
        private let stderr: AsyncThrowingStream<Data, Error>.Continuation
        private let lock = NSLock()
        private var ended = false

        init() {
            (stdoutLines, stdout) = AsyncThrowingStream<Data, Error>.makeStream()
            (stderrLines, stderr) = AsyncThrowingStream<Data, Error>.makeStream()
        }

        var processID: Int32 { 1 }
        func writeLine(_ data: Data) throws {}
        func closeStdin() {}
        func sendSignal(_ sig: Int32) { end() }
        func forceCloseStreams() { end() }
        func wait() async -> Int32 {
            while !lock.withLock({ ended }) { try? await Task.sleep(for: .milliseconds(10)) }
            return 137
        }

        func end() {
            lock.withLock { ended = true }
            stdout.finish()
            stderr.finish()
        }
    }

    /// A workspace port that serves containers, hands out one process and remembers who attached.
    actor LossPort: HydrangeaWorkspaceExecPort {
        let handle = StayingHandle()
        private(set) var attachments = 0
        private(set) var launched = false
        private var lost: (@Sendable () async -> Void)?

        nonisolated var servesContainers: Bool { true }

        func prepare(
            _ placement: WorkspacePlacement, session: SessionID, endpoint: ToolEndpointLease?
        ) async throws -> PreparedWorkspace {
            guard case .container(let spec) = placement else { throw CancellationError() }
            return PreparedWorkspace(
                placement: placement, workdir: spec.workdir, containerName: spec.name)
        }

        func launch(_ spec: ProcessSpec, in workspace: PreparedWorkspace, as user: WorkspaceUser?)
            async throws -> any ProcessHandle
        {
            launched = true
            return handle
        }

        func attachRun(
            _ workspace: PreparedWorkspace, onLost: @escaping @Sendable () async -> Void
        ) async -> WorkspaceRunAttachment? {
            attachments += 1
            lost = onLost
            return WorkspaceRunAttachment(id: "attachment-\(attachments)")
        }

        func release(_ workspace: PreparedWorkspace, attachment: WorkspaceRunAttachment?) async {
            lost = nil
        }

        func diagnoseAbnormalExit(_ workspace: PreparedWorkspace) async -> WorkspaceExitDiagnosis? {
            nil
        }

        /// The host replaced the workspace: every attached run hears it.
        func loseWorkspace() async {
            let handler = lost
            lost = nil
            await handler?()
        }
    }

    actor Endpoint: HydrangeaToolEndpointPort {
        func lease(_ request: ToolEndpointRequest, callbacks: ToolEndpointCallbacks) async throws
            -> ToolEndpointLease
        {
            ToolEndpointLease(
                token: "tok-1", url: "http://127.0.0.1:9/mcp",
                mcpConfigJSON: #"{"mcpServers":{"host":{"type":"http","url":"http://127.0.0.1:9/mcp"}}}"#,
                tools: [], serverName: "host")
        }
        func release(_ lease: ToolEndpointLease) async {}
        func skipToolCall(_ lease: ToolEndpointLease, call: ToolCall) async {}
    }

    struct Factory: BackendHostFactory {
        let base = FakeRuntimeHost()
        let endpoint = Endpoint()
        let port = LossPort()
        func approvals(for session: SessionID) -> any HydrangeaApprovalBroker {
            base.approvals(for: session)
        }
        var approvalPolicy: any HydrangeaApprovalPolicy { base.approvalPolicy }
        var credentials: any HydrangeaCredentialPort { base.credentials }
        var workspaces: any HydrangeaWorkspaceExecPort { port }
        var toolEndpoint: any HydrangeaToolEndpointPort { endpoint }
        var supervision: any HydrangeaProcessSupervisionPort { base.supervision }
        var editGate: (any HydrangeaEditGatePort)? { base.editGate }
        func makeProcessHost() -> AgentProcessHost { AgentProcessHost() }
    }

    /// The events of one run, collected off the test's own task.
    final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var kinds: [AgentEvent.Kind] = []
        private var done = false
        func add(_ kind: AgentEvent.Kind) { lock.withLock { kinds.append(kind) } }
        func finish() { lock.withLock { done = true } }
        var all: [AgentEvent.Kind] { lock.withLock { kinds } }
        var finished: Bool { lock.withLock { done } }
    }

    private func eventually(
        timeout: Duration = .seconds(20), _ condition: @Sendable () async -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    @Test(.timeLimit(.minutes(2)))
    func aContainerLossReachesTheBackendOnLinux() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent("claude-loss-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let factory = Factory()
        let backend = ClaudeCodeBackend(
            configuration: .init(executable: "/nonexistent/claude"),
            backendHost: AgentBackendHost(
                factory: factory, approvals: factory.approvals(for: session),
                policy: AgentHostPolicy()),
            hostData: ClaudeHostData())
        let run = RunSpec(
            sessionID: session, worktree: dir.path, prompt: AgentInput(text: "hello"),
            container: ContainerSpec(
                name: "loss-container", image: "img", mounts: [], workdir: dir.path, env: [:],
                idleTimeout: 60, agentHomeStaging: "/staging", agentHomeWritable: "/home"),
            extraEnv: ["CLAUDE_CONFIG_DIR": dir.path], extensions: RunExtensions())

        let collected = Collected()
        let consumer = Task {
            do {
                for try await event in backend.start(run) { collected.add(event.kind) }
            } catch {}
            collected.finish()
        }
        defer {
            factory.port.handle.end()
            consumer.cancel()
        }

        #expect(await eventually { await factory.port.launched })
        // The run registered with its workspace as soon as the container was up.
        #expect(await factory.port.attachments == 1)

        await factory.port.loseWorkspace()
        #expect(await eventually { collected.finished }, "the run outlived its lost container")
        let kinds = collected.all
        let errors = kinds.compactMap { kind -> AgentError? in
            if case .error(let error) = kind { return error }
            return nil
        }
        #expect(errors.contains { $0.recoverable }, "a retryable error names the loss: \(kinds.map(\.tag))")
        let finished = kinds.compactMap { kind -> RunFinished? in
            if case .runFinished(let finished) = kind { return finished }
            return nil
        }
        #expect(finished.map(\.outcome) == [.errored])
        await backend.shutdown()
    }
}

#endif
