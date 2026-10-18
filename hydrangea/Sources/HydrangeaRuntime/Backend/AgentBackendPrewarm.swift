import Foundation
import HydrangeaProtocol

/// Exact material loaded by an inert process. A newer cursor is a different process, not an
/// invitation to continue an old in-memory thread against newly restored files.
public struct AgentPrewarmIdentity: Hashable, Sendable {
    public var sessionID: SessionID
    public var ownerGeneration: UInt64
    public var workspaceGeneration: UInt64
    public var laneCursor: UInt64
    public var transcriptCursor: UInt64
    public var worktree: String
    public var nativePath: String
    public var nativeRevision: String
    public var backendSessionID: String

    public init(sessionID: SessionID, ownerGeneration: UInt64, workspaceGeneration: UInt64,
                transcriptCursor: UInt64, worktree: String, nativePath: String,
                nativeRevision: String, backendSessionID: String, laneCursor: UInt64 = 0) {
        self.sessionID = sessionID
        self.ownerGeneration = ownerGeneration
        self.workspaceGeneration = workspaceGeneration
        self.laneCursor = laneCursor
        self.transcriptCursor = transcriptCursor
        self.worktree = worktree
        self.nativePath = nativePath
        self.nativeRevision = nativeRevision
        self.backendSessionID = backendSessionID
    }
}

public struct AgentPrewarmRequest: Sendable {
    public let identity: AgentPrewarmIdentity
    public let run: RunSpec
    public init(identity: AgentPrewarmIdentity, run: RunSpec) {
        self.identity = identity
        self.run = run
    }
}

public struct AgentPrewarmHandle: Hashable, Sendable {
    public let id: UUID
    public let identity: AgentPrewarmIdentity
    public init(identity: AgentPrewarmIdentity) {
        self.id = UUID()
        self.identity = identity
    }
}

/// Promotion authorizes reuse; it does not start a model turn. The normal resume entry point
/// still owns the first input, including B7's decision to ask before redoing a step.
public protocol AgentBackendPrewarm: AgentBackend {
    func prewarm(for request: AgentPrewarmRequest) async throws -> AgentPrewarmHandle
    func promote(_ handle: AgentPrewarmHandle, claimedGeneration: UInt64) async throws
    func discard(_ handle: AgentPrewarmHandle) async
    /// The claimed controller may be waiting for a redo decision. Expiry must release that
    /// idle attach, but cannot interrupt a turn that already consumed the handle.
    func discardIfIdle(_ handle: AgentPrewarmHandle) async
}

public enum AgentPrewarmError: Error, Sendable {
    case unavailable, stale, unclaimed, discarded, incompatibleRun
}

/// One suspended launch shared by the adapter's warm and ordinary resume entry points.
/// Readiness means provider initialization finished, never that ownership was acquired.
public actor AgentPrewarmGate {
    public nonisolated let events: AsyncThrowingStream<AgentEvent, Error>
    public nonisolated let continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation
    private var ready = false
    private var claimed = false
    private var ended = false
    private var readyWaiter: CheckedContinuation<Void, Error>?
    private var inputWaiter: CheckedContinuation<RunSpec, Error>?
    private var input: RunSpec?

    public init() {
        (events, continuation) = AsyncThrowingStream.makeStream()
    }

    public func waitUntilReady() async throws {
        if ended { throw AgentPrewarmError.discarded }
        if ready { return }
        try await withCheckedThrowingContinuation { readyWaiter = $0 }
    }

    public func holdFirstInput() async throws -> RunSpec {
        guard !ended else { throw AgentPrewarmError.discarded }
        ready = true
        readyWaiter?.resume(); readyWaiter = nil
        if let input { return input }
        return try await withCheckedThrowingContinuation { inputWaiter = $0 }
    }

    public func authorize() throws {
        guard ready, !ended, !claimed else { throw AgentPrewarmError.stale }
        claimed = true
    }

    public var isAuthorized: Bool { claimed && !ended }
    public var hasReleasedInput: Bool { input != nil }

    /// Expiry and first input race on this actor. Once input wins, expiry cannot kill its turn.
    public func discardIfUnreleased() -> Bool {
        guard input == nil, !ended else { return false }
        finish(AgentPrewarmError.discarded)
        return true
    }

    public func release(with run: RunSpec) throws {
        guard claimed, !ended, input == nil else { throw AgentPrewarmError.unclaimed }
        input = run
        inputWaiter?.resume(returning: run); inputWaiter = nil
    }

    public func finish(_ error: (any Error)? = nil) {
        ended = true
        readyWaiter?.resume(throwing: error ?? AgentPrewarmError.discarded); readyWaiter = nil
        inputWaiter?.resume(throwing: error ?? AgentPrewarmError.discarded); inputWaiter = nil
        continuation.finish(throwing: error)
    }
}
