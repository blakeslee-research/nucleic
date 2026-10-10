import Foundation

/// Where an agent run stood when it paused at a durable step boundary (platform plan A4,
/// hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md §4.3). An adapter's `pauseAtNextStep()` returns one,
/// B2 carries it on a transfer, and A5's `resume(at:)` continues the *same turn* from it on another
/// host. It is a typed wire DTO, not an opaque blob (owner decision 2026-10-09), so the transfer
/// layer can validate and fence on it.
///
/// **Versioned and closed.** `version` is the schema generation. A decoder that sees a higher
/// version than `currentVersion` refuses the checkpoint (`DecodingError`), so a transfer to an
/// older host falls back to a quiescent move instead of resuming from fields it would silently
/// drop. `NativeTranscriptPosition.Boundary` is closed at version 1 for the same reason: a new
/// backend's boundary is a version bump. Additive optional keys do not bump the version.
///
/// The byte encoding (`ProtocolJSON`, sorted keys) is pinned by the corpus under
/// `hydrangea/fixtures/runtime-checkpoint/v1/` (`AgentStepCheckpointFixtureTests`), not by the
/// frozen `protocol-abi` corpus.
public struct AgentStepCheckpoint: Sendable, Codable, Equatable {
    public static let currentVersion = 1

    public let version: Int
    public let sessionID: SessionID
    public let backend: BackendID
    public let turn: TurnPosition
    /// Steps durably completed in this turn when the pause landed.
    public let stepIndex: Int
    /// The backend's native session and how far into its transcript the boundary is.
    public let native: NativeTranscriptPosition
    /// The call the run stopped in front of, to be executed first on resume. Claude's `defer`
    /// leaves one (`deferred_tool_use`); Codex pauses between calls, so it has none.
    public let pendingToolCall: PendingToolCall?
    /// Approvals still unanswered when the pause landed (from the approval broker).
    public let pendingApprovals: [PendingApproval]
    public let worktree: WorktreePin
    /// Enough to rebuild the resume spec at the destination.
    public let resume: ResumeContext
    public let createdAt: Date

    public init(
        version: Int = AgentStepCheckpoint.currentVersion,
        sessionID: SessionID, backend: BackendID, turn: TurnPosition, stepIndex: Int,
        native: NativeTranscriptPosition, pendingToolCall: PendingToolCall?,
        pendingApprovals: [PendingApproval], worktree: WorktreePin, resume: ResumeContext,
        createdAt: Date
    ) {
        self.version = version
        self.sessionID = sessionID
        self.backend = backend
        self.turn = turn
        self.stepIndex = stepIndex
        self.native = native
        self.pendingToolCall = pendingToolCall
        self.pendingApprovals = pendingApprovals
        self.worktree = worktree
        self.resume = resume
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case version, sessionID, backend, turn, stepIndex, native, pendingToolCall
        case pendingApprovals, worktree, resume, createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .version)
        guard version >= 1, version <= Self.currentVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .version, in: c,
                debugDescription: "Unsupported AgentStepCheckpoint version \(version)")
        }
        self.version = version
        self.sessionID = try c.decode(SessionID.self, forKey: .sessionID)
        self.backend = try c.decode(BackendID.self, forKey: .backend)
        self.turn = try c.decode(TurnPosition.self, forKey: .turn)
        self.stepIndex = try c.decode(Int.self, forKey: .stepIndex)
        self.native = try c.decode(NativeTranscriptPosition.self, forKey: .native)
        self.pendingToolCall = try c.decodeIfPresent(PendingToolCall.self, forKey: .pendingToolCall)
        self.pendingApprovals = try c.decode([PendingApproval].self, forKey: .pendingApprovals)
        self.worktree = try c.decode(WorktreePin.self, forKey: .worktree)
        self.resume = try c.decode(ResumeContext.self, forKey: .resume)
        self.createdAt = try c.decode(Date.self, forKey: .createdAt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(sessionID, forKey: .sessionID)
        try c.encode(backend, forKey: .backend)
        try c.encode(turn, forKey: .turn)
        try c.encode(stepIndex, forKey: .stepIndex)
        try c.encode(native, forKey: .native)
        try c.encodeIfPresent(pendingToolCall, forKey: .pendingToolCall)
        try c.encode(pendingApprovals, forKey: .pendingApprovals)
        try c.encode(worktree, forKey: .worktree)
        try c.encode(resume, forKey: .resume)
        try c.encode(createdAt, forKey: .createdAt)
    }
}

extension AgentStepCheckpoint {
    /// Which turn the pause interrupted.
    public struct TurnPosition: Sendable, Codable, Equatable {
        /// Nucleic's turn counter. The adapter does not know it, so it is nil until the host
        /// stamps the checkpoint.
        public let turnIndex: Int?
        /// The backend's own turn id (Codex `turn.id`); nil for Claude, which has none.
        public let nativeTurnID: String?

        public init(turnIndex: Int?, nativeTurnID: String?) {
            self.turnIndex = turnIndex
            self.nativeTurnID = nativeTurnID
        }
    }

    /// The backend's native transcript at the boundary. The bytes travel separately (transfer
    /// chunks or shards); this only says which file and how far it is valid.
    public struct NativeTranscriptPosition: Sendable, Codable, Equatable {
        public let backendSessionID: String
        /// Relative to the backend's home (`projects/<hash>/<id>.jsonl` for Claude,
        /// `sessions/YYYY/MM/DD/rollout-….jsonl` for Codex), because the home differs per host.
        /// Nil when the adapter never learned the path.
        public let relativePath: String?
        /// The file is valid up to here. Nil when the adapter could not read the file (e.g. it
        /// lives only inside a container).
        public let byteLength: UInt64?
        /// Lowercase hex SHA-256 of bytes `[0, byteLength)`, when `byteLength` is known.
        public let sha256: String?
        public let boundary: Boundary

        public init(
            backendSessionID: String, relativePath: String?, byteLength: UInt64?,
            sha256: String?, boundary: Boundary
        ) {
            self.backendSessionID = backendSessionID
            self.relativePath = relativePath
            self.byteLength = byteLength
            self.sha256 = sha256
            self.boundary = boundary
        }

        /// The native record that makes the boundary durable. Closed at version 1.
        public enum Boundary: Sendable, Codable, Equatable {
            /// Claude Code: the `hook_deferred_tool` marker a PreToolUse `defer` writes after the
            /// pending `tool_use` (F4_CLAUDE_RESUME). `claude -p --resume <id>` runs that call.
            case claudeDeferMarker(toolUseID: String)
            /// Codex app-server: the `function_call_output` for this call landed in the rollout
            /// (F4_CODEX_RESUME). `thread/resume` + `turn/start {input: []}` continues.
            case codexFunctionCallOutput(callID: String)

            private enum CodingKeys: String, CodingKey { case kind, toolCallID }

            public init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                let kind = try c.decode(String.self, forKey: .kind)
                let id = try c.decode(String.self, forKey: .toolCallID)
                switch kind {
                case "claudeDeferMarker": self = .claudeDeferMarker(toolUseID: id)
                case "codexFunctionCallOutput": self = .codexFunctionCallOutput(callID: id)
                default:
                    throw DecodingError.dataCorruptedError(
                        forKey: .kind, in: c, debugDescription: "Unknown step boundary \(kind)")
                }
            }

            public func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                switch self {
                case .claudeDeferMarker(let id):
                    try c.encode("claudeDeferMarker", forKey: .kind)
                    try c.encode(id, forKey: .toolCallID)
                case .codexFunctionCallOutput(let id):
                    try c.encode("codexFunctionCallOutput", forKey: .kind)
                    try c.encode(id, forKey: .toolCallID)
                }
            }
        }
    }

    /// The tool call the run stopped in front of. Its own DTO rather than `ToolCall`, so the
    /// checkpoint schema does not move when the transcript's tool-call payload does.
    public struct PendingToolCall: Sendable, Codable, Equatable {
        public let toolCallID: String
        public let toolName: String
        /// The input as recorded on the source host. Absolute paths in it name the source
        /// worktree (`WorktreePin.path`); the resuming adapter rewrites them.
        public let input: JSONValue

        public init(toolCallID: String, toolName: String, input: JSONValue) {
            self.toolCallID = toolCallID
            self.toolName = toolName
            self.input = input
        }
    }

    /// An approval that was outstanding when the pause landed. The destination re-asks it.
    public struct PendingApproval: Sendable, Codable, Equatable {
        public let approvalID: ApprovalID
        public let toolCallID: String?
        public let toolName: String
        public let input: JSONValue
        public let title: String
        public let createdAt: Date

        public init(
            approvalID: ApprovalID, toolCallID: String?, toolName: String, input: JSONValue,
            title: String, createdAt: Date
        ) {
            self.approvalID = approvalID
            self.toolCallID = toolCallID
            self.toolName = toolName
            self.input = input
            self.title = title
            self.createdAt = createdAt
        }

        public init(_ request: ApprovalRequest) {
            self.init(
                approvalID: request.id, toolCallID: request.toolCallID,
                toolName: request.toolName, input: request.input, title: request.title,
                createdAt: request.createdAt)
        }
    }

    /// The worktree the boundary is consistent with. Minimal and worktree-scoped on purpose:
    /// `HydrangeaMaterializationPin` pins a whole project's lanes, which is B2's business.
    public struct WorktreePin: Sendable, Codable, Equatable {
        /// The worktree's absolute path on the source host: the prefix a resume rewrites in
        /// replayed absolute paths (`PreToolUse` `updatedInput` for Claude).
        public let path: WorktreePath
        public let branch: String?
        /// `HEAD` when the pause landed; nil until the host stamps it.
        public let headCommit: String?
        /// Digest of the uncommitted-tree snapshot B2 ships; nil until the host stamps it.
        public let uncommittedDigest: String?

        public init(
            path: WorktreePath, branch: String?, headCommit: String?, uncommittedDigest: String?
        ) {
            self.path = path
            self.branch = branch
            self.headCommit = headCommit
            self.uncommittedDigest = uncommittedDigest
        }
    }

    /// What the native CLI does not persist across a resume, so the destination must pass again.
    public struct ResumeContext: Sendable, Codable, Equatable {
        public let model: String?
        public let effort: String?
        public let autoApprove: Bool
        public let sandbox: SandboxMode?

        public init(model: String?, effort: String?, autoApprove: Bool, sandbox: SandboxMode?) {
            self.model = model
            self.effort = effort
            self.autoApprove = autoApprove
            self.sandbox = sandbox
        }
    }
}
