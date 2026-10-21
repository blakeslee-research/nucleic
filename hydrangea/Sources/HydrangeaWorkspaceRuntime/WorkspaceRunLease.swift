import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaWorkspaces

/// Host composition builds the real plugin backend with an AgentBackendHost. Its host-run
/// launcher MUST use `workspaces` (which is bound to the admitted provider hold), not a host shell.
public protocol WorkspaceRunBackendFactory: Sendable {
    func makeBackend(_ backend: BackendID, lease: WorkspaceLease,
                     specification: WorkspaceSpec, workspaces: any HydrangeaWorkspaceExecPort, peer: RunLeasePeer)
        async throws -> any AgentBackend
}

/// A plugin sees a host placement but its launches are confined to the admitted guest hold.
/// This avoids a second acquisition and stamps every CLI exec with the lease owner at the gate.
public struct WorkspaceRunLeaseExec: HydrangeaWorkspaceExecPort {
    public let provider: any WorkspaceExecProvider
    public let lease: WorkspaceLease
    public let workdir: String
    public var servesContainers: Bool { lease.workspace.workspaceClass == .sessionContainer || lease.workspace.workspaceClass == .scratchContainer }
    public init(provider: any WorkspaceExecProvider, lease: WorkspaceLease, workdir: String) {
        self.provider = provider; self.lease = lease; self.workdir = workdir
    }
    public func prepare(_ placement: WorkspacePlacement, session: SessionID,
                        endpoint: ToolEndpointLease?) async throws -> PreparedWorkspace {
        guard session == lease.owner else { throw WorkspaceExecError.unknownLease }
        return PreparedWorkspace(placement: placement, workdir: workdir,
            containerName: servesContainers ? lease.physicalName : nil,
            instrumentationEnv: endpoint?.hookEnv ?? [:], leaseID: lease.id)
    }
    public func launch(_ spec: ProcessSpec, in workspace: PreparedWorkspace, as user: WorkspaceUser?)
        async throws -> any ProcessHandle {
        guard workspace.leaseID == lease.id else { throw WorkspaceExecError.unknownLease }
        return try await provider.exec(WorkspaceExec(
            argv: [spec.executable] + spec.args, env: spec.env, workdir: spec.cwd, user: user,
            stdin: spec.stdinMode, attribution: WorkspaceExecAttribution(sessionID: lease.owner)), in: lease)
    }
    public func attachRun(_ workspace: PreparedWorkspace, onLost: @escaping @Sendable () async -> Void)
        async -> WorkspaceRunAttachment? { await provider.attach(lease, onLost: onLost) }
    public func release(_ workspace: PreparedWorkspace, attachment: WorkspaceRunAttachment?) async {}
    public func diagnoseAbnormalExit(_ workspace: PreparedWorkspace) async -> WorkspaceExitDiagnosis? { nil }
}

/// One-slot handoff: a disconnected owner's full exec ring back-pressures event production.
private actor RunLeasePipe {
    private var item: Data?
    private var reader: CheckedContinuation<Data?, Never>?
    private var writers: [CheckedContinuation<Void, Never>] = []
    private var ended = false
    func write(_ bytes: Data) async throws {
        while item != nil && !ended {
            await withCheckedContinuation { writers.append($0) }
        }
        guard !ended else { throw LeaseStreamError.closed }
        if let reader { self.reader = nil; reader.resume(returning: bytes) }
        else { item = bytes }
    }
    func next() async -> Data? {
        if let item { self.item = nil; wake(); return item }
        if ended { return nil }
        return await withCheckedContinuation { reader = $0 }
    }
    private func wake() { let held = writers; writers = []; for w in held { w.resume() } }
    func finish() { ended = true; reader?.resume(returning: nil); reader = nil; wake() }
}

/// The grantor represents the backend's ordered event/RPC stream as a byte-native process, so
/// the node's existing ring, restart handling, write-back and exit discipline apply unchanged.
public final class WorkspaceRunLeaseProcess: ProcessHandle, Sendable {
    public let stdoutBytes: AsyncThrowingStream<Data, Error>
    public let stderrBytes = AsyncThrowingStream<Data, Error> { $0.finish() }
    public var stdoutLines: AsyncThrowingStream<Data, Error> { stdoutBytes }
    public var stderrLines: AsyncThrowingStream<Data, Error> { stderrBytes }
    public let processID: Int32 = 0
    public let hasByteStreams = true
    private let input: AsyncStream<Data>.Continuation
    private let worker: Task<Int32, Never>
    private let inputTask: Task<Void, Never>
    private let peer: RunLeasePeer
    private let pipe: RunLeasePipe

    public init(request: LeaseRunRequest, lease: WorkspaceLease,
                specification: WorkspaceSpec, workspaces: any HydrangeaWorkspaceExecPort, workdir: String,
                factory: any WorkspaceRunBackendFactory) throws {
        guard let backendID = BackendID(rawValue: request.backend) else {
            throw BackendError.unsupported(request.backend)
        }
        let spec = try RunLeaseCoding.decode(RunLeaseSpecification.self, request.specification)
        let pipe = RunLeasePipe()
        self.pipe = pipe
        stdoutBytes = AsyncThrowingStream(unfolding: { await pipe.next() })
        let peer = RunLeasePeer(send: { try await pipe.write($0) })
        self.peer = peer
        let (inputs, input) = AsyncStream<Data>.makeStream()
        self.input = input
        inputTask = Task {
            do { for await bytes in inputs { try await peer.receive(bytes) } }
            catch { await peer.close(); await pipe.finish() }
        }
        worker = Task {
            var backend: (any AgentBackend)?
            var code: Int32 = 0
            do {
                let made = try await factory.makeBackend(backendID, lease: lease,
                    specification: specification, workspaces: workspaces, peer: peer)
                backend = made
                let stream: AsyncThrowingStream<AgentEvent, Error>
                let container: ContainerSpec?
                if case .container(let value) = specification { container = value } else { container = nil }
                if let native = spec.backendSessionID {
                    stream = made.resume(spec.resume(session: lease.owner, workdir: workdir, nativeID: native,
                                                     container: container))
                } else { stream = made.start(spec.start(session: lease.owner, workdir: workdir, container: container)) }
                for try await event in stream {
                    try Task.checkCancellation()
                    guard event.sessionID == lease.owner else { throw LeaseStreamError.invalidFrame }
                    try await peer.notify("event", RunLeaseCoding.encode(event))
                }
            } catch {
                code = 1
                try? await peer.notify("failure", .string(String(describing: error)))
            }
            await backend?.shutdown()
            await peer.close()
            await pipe.finish()
            input.finish()
            return code
        }
    }
    public func writeLine(_ data: Data) throws { try writeBytes(data) }
    public func writeBytes(_ data: Data) throws {
        if case .terminated = input.yield(data) { throw LeaseStreamError.closed }
    }
    public func closeStdin() { input.finish() }
    public func sendSignal(_ sig: Int32) {
        worker.cancel(); input.finish(); inputTask.cancel()
        Task { await peer.close(); await pipe.finish() }
    }
    public func forceCloseStreams() { sendSignal(9) }
    public func wait() async -> Int32 { await worker.value }
}

/// Owner's stream. The owner's transcript writer assigns canonical event sequence numbers.
public struct WorkspaceRunLease: Sendable {
    public typealias OwnerHandler = @Sendable (RunLeasePeer, String, JSONValue) async throws -> JSONValue
    public let events: AsyncThrowingStream<AgentEvent, Error>
    public let process: any ProcessHandle
    public let peer: RunLeasePeer
    public init(process: any ProcessHandle, owner: SessionID,
                serve: @escaping OwnerHandler,
                finished: @escaping @Sendable () async -> Void) async {
        self.process = process
        let peer = RunLeasePeer(send: { try process.writeBytes($0) })
        self.peer = peer
        let (events, continuation) = AsyncThrowingStream<AgentEvent, Error>.makeStream()
        self.events = events
        let relay = RunLeaseOwnerEvents(owner: owner, continuation: continuation)
        await peer.install { method, value in
            if method == "event" {
                let event = try RunLeaseCoding.decode(AgentEvent.self, value)
                try await relay.append(event)
                return .null
            }
            if method == "failure" {
                await relay.noteFailure(value.stringValue ?? "Run failed")
                return .null
            }
            return try await serve(peer, method, value)
        }
        let task = Task {
            do {
                for try await bytes in process.stdoutBytes { try await peer.receive(bytes) }
                try await peer.finish()
                let code = await process.wait() // includes write-back fence
                if let failure = await relay.backendFailure { throw LeaseStreamError.remote(failure) }
                if code != 0 { throw LeaseStreamError.remote("Run exited with \(code)") }
                await relay.finish()
            } catch { await relay.finish(error: error); process.sendSignal(9) }
            await peer.close()
            await finished()
        }
        continuation.onTermination = { @Sendable termination in
            if case .cancelled = termination { task.cancel(); process.sendSignal(15) }
        }
    }
}

/// A terminal backend event must not settle the owner's session ahead of the write-back fence.
/// Keep its ordered suffix until the exec exit is complete; on loss the caller gets the loss
/// instead of a misleading successful runFinished from before the grantor disappeared.
private actor RunLeaseOwnerEvents {
    let owner: SessionID
    let continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation
    var terminal: [AgentEvent] = []
    var backendFailure: String?
    init(owner: SessionID, continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation) {
        self.owner = owner; self.continuation = continuation
    }
    func append(_ event: AgentEvent) throws {
        guard event.sessionID == owner else { throw LeaseStreamError.invalidFrame }
        if case .runFinished = event.kind { terminal.append(event) }
        else if !terminal.isEmpty { terminal.append(event) }
        else { continuation.yield(event) }
        guard terminal.count <= 256 else { throw LeaseStreamError.oversizedFrame }
    }
    func noteFailure(_ failure: String) { backendFailure = failure }
    func finish(error: Error? = nil) {
        if error == nil { for event in terminal { continuation.yield(event) } }
        terminal.removeAll()
        continuation.finish(throwing: error)
    }
}
