import Foundation
import HydrangeaProtocol

// MARK: - The backend protocol (BACKEND_PROTOCOL §2)

public protocol AgentBackend: Sendable {
    static var id: BackendID { get }
    var capabilities: BackendCapabilities { get }

    /// Begin a fresh run in a prepared worktree. Returns the live event stream.
    func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error>

    /// Reattach to an existing backend session (native resume).
    func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error>

    /// Queue a follow-up user turn on a running session.
    func send(_ input: AgentInput) async throws

    /// Answer an outstanding approval. `responder` is the resolving device's `ResponderLabel`,
    /// recorded as `ApprovalResolved.decidedBy`. Throws if the backend lacks interactive approvals.
    func respond(to approvalID: ApprovalID, _ decision: Decision, by responder: String) async throws

    /// Cooperative interrupt of the current turn (keeps session resumable).
    func interrupt() async

    /// Abandon a single in-flight tool call that appears stuck (the user tapped **Skip** on it),
    /// returning a synthetic "skipped" result to the agent so it stops blocking on that call and
    /// moves on — without interrupting the rest of the turn. Only the long-running host/VM exec calls
    /// support this; every other call (and any backend without the notion) is a no-op.
    func skipToolCall(_ call: ToolCall) async

    /// Resolve a "command looks hung" alert the harness raised for an in-flight host or scratch-
    /// container command (the host's stall detector, see `ProcessStallConfig`). `kill` tears down
    /// that command's process tree / guest process group and its tool call returns a real
    /// terminated result; otherwise the alert is dismissed and the command keeps running. No-op for
    /// a `stallID` with no live alert.
    func resolveProcessStall(stallID: String, kill: Bool) async

    /// Tear down every background watch (the host's monitor tool) this session has armed, returning
    /// each stopped watch's label. This is the user's deliberate end to a wait: a turn that ended
    /// with a watch armed leaves the chat parked "Monitoring…" until the watch fires, and this is the
    /// Stop that ends it. Silent by design — the person pressing Stop is looking at the chat, so
    /// waking the agent for a turn that only says "your watches were stopped" buys nothing. Returns
    /// an empty array when nothing was armed.
    func stopArmedMonitors() async -> [String]

    /// Terminate the process/connection and release resources.
    func shutdown() async

    /// Whether this backend can park a turn at a durable step boundary (platform plan A4) and so
    /// honor `pauseAtNextStep()`. The host reads it before offering a live move; `false` means
    /// only a quiescent move is possible.
    var supportsStepBoundaries: Bool { get }

    /// Arm a pause at the next durable step boundary of the running turn and return once the
    /// backend is parked there with its process gone (A4). On return the event stream has finished
    /// **without** a `runFinished`: the turn is paused, not over. Throws `BackendError.unsupported`
    /// when `supportsStepBoundaries` is false and `BackendError.notRunning` when no turn is running
    /// or the turn ended before reaching a boundary.
    func pauseAtNextStep() async throws -> AgentStepCheckpoint

    /// Continue the paused turn a checkpoint describes, with no new user message (A5). `spec`
    /// carries what the native CLI does not persist (permissions, tools, model).
    func resume(at checkpoint: AgentStepCheckpoint, spec: ResumeSpec)
        -> AsyncThrowingStream<AgentEvent, Error>
}

extension AgentBackend {
    /// Default: nothing to skip. Backends without abandonable in-flight tool calls (Codex, Grok)
    /// inherit this no-op.
    public func skipToolCall(_ call: ToolCall) async {}

    /// Default: no platform-command stall alerts to resolve. Backends that don't run such commands
    /// inherit this no-op.
    public func resolveProcessStall(stallID: String, kill: Bool) async {}

    /// Default: nothing armed. Only a backend that owns monitor watches overrides this; every other
    /// backend inherits this no-op.
    public func stopArmedMonitors() async -> [String] { [] }

    /// Default: no durable step boundary. Grok, ACP and `codex exec` inherit this.
    public var supportsStepBoundaries: Bool { false }

    /// Default: unsupported, matching `supportsStepBoundaries == false`.
    public func pauseAtNextStep() async throws -> AgentStepCheckpoint {
        throw BackendError.unsupported("\(Self.id.rawValue) has no durable step boundary")
    }

    /// Default: unsupported. A5 implements it for the backends that support step boundaries.
    public func resume(at checkpoint: AgentStepCheckpoint, spec: ResumeSpec)
        -> AsyncThrowingStream<AgentEvent, Error>
    {
        AsyncThrowingStream {
            $0.finish(throwing: BackendError.unsupported(
                "\(Self.id.rawValue) cannot resume at a step checkpoint"))
        }
    }
}

public enum BackendError: Error, Sendable {
    case unsupported(String)
    case notRunning
    case spawnFailed(String)
    case protocolViolation(String)
}
