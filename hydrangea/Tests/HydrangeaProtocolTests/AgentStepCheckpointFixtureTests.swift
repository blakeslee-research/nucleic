import Foundation
import Testing

@testable import HydrangeaProtocol

/// Byte-for-byte pins for the A4 step checkpoint (`hydrangea/fixtures/runtime-checkpoint/v1/`).
///
/// Its own corpus, not `protocol-abi`: that one is one vector per `ClientMsg`/`HostMsg` tag and v2
/// is frozen at 264 files. Each vector here is a checkpoint variant (no pending work, a pending
/// tool call, pending approvals, each backend that has a durable boundary). The encoding is
/// `ProtocolJSON` (sorted keys, `deferredToDate` dates), the same pinned codec as the wire.
///
/// After an intentional schema change, regenerate from the `hydrangea/` package root with:
///
///     NUCLEIC_UPDATE_RUNTIME_CHECKPOINT=1 swift test --filter AgentStepCheckpointFixtureTests
///
/// and review the diff as a wire change. A change that is not additive bumps
/// `AgentStepCheckpoint.currentVersion` and starts a `v2/` corpus instead.
@Suite struct AgentStepCheckpointFixtureTests {
    private static let corpus: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // HydrangeaProtocolTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // package root
        .appendingPathComponent("fixtures/runtime-checkpoint/v1", isDirectory: true)

    private static let createdAt = Date(timeIntervalSinceReferenceDate: 813_000_000)
    private static let session = SessionID(rawValue: "6F0D1C2B-0000-4000-8000-00000000A4A4")

    /// Every vector, by file stem. Adding a variant adds a file; the count pin below catches both.
    static let vectors: [(name: String, checkpoint: AgentStepCheckpoint)] = [
        ("minimal", AgentStepCheckpoint(
            sessionID: session, backend: .claudeCode,
            turn: .init(turnIndex: nil, nativeTurnID: nil), stepIndex: 0,
            native: .init(
                backendSessionID: "385cdff3-d1af-47b6-8863-dea9039258a4", relativePath: nil,
                byteLength: nil, sha256: nil,
                boundary: .claudeDeferMarker(toolUseID: "toolu_01PtSNMUV2AWF8aspL2T88q8")),
            pendingToolCall: nil, pendingApprovals: [],
            worktree: .init(
                path: "/Users/dev/proj/.nucleic/worktrees/a4", branch: nil, headCommit: nil,
                uncommittedDigest: nil),
            resume: .init(model: nil, effort: nil, autoApprove: false, sandbox: nil),
            createdAt: createdAt)),
        ("claude-defer", AgentStepCheckpoint(
            sessionID: session, backend: .claudeCode,
            turn: .init(turnIndex: 3, nativeTurnID: nil), stepIndex: 1,
            native: .init(
                backendSessionID: "385cdff3-d1af-47b6-8863-dea9039258a4",
                relativePath: "projects/-tmp-f4-run-hostA-work/385cdff3-d1af-47b6-8863-dea9039258a4.jsonl",
                byteLength: 18_342,
                sha256: "9f2c4a0e5b1d3c7a8e6f4b2d0c9a7e5f3b1d9c7a5e3f1b9d7c5a3e1f9b7d5c3a",
                boundary: .claudeDeferMarker(toolUseID: "toolu_019aVfmJ2XHwBM4TV2DsoTw1")),
            pendingToolCall: .init(
                toolCallID: "toolu_019aVfmJ2XHwBM4TV2DsoTw1", toolName: "Write",
                input: .object([
                    "file_path": .string("/Users/dev/proj/.nucleic/worktrees/a4/b.txt"),
                    "content": .string("HYDRANGEA RESUME SPIKE ALPHA\n"),
                ])),
            pendingApprovals: [],
            worktree: .init(
                path: "/Users/dev/proj/.nucleic/worktrees/a4", branch: "nucleic/a4",
                headCommit: "9b1054d39e0f1a2b3c4d5e6f708192a3b4c5d6e7", uncommittedDigest: nil),
            resume: .init(
                model: "claude-opus-5-5", effort: "high", autoApprove: false,
                sandbox: .workspaceWrite),
            createdAt: createdAt)),
        ("codex-output", AgentStepCheckpoint(
            sessionID: session, backend: .codex,
            turn: .init(turnIndex: 2, nativeTurnID: "019a11dc-6000-7000-8000-00000000c0de"),
            stepIndex: 1,
            native: .init(
                backendSessionID: "01a11dc6-5adf-7b42-be22-7ed16e3e3521",
                relativePath: "sessions/2026/10/08/rollout-2026-10-08T23-08-21-01a11dc6-5adf-7b42-be22-7ed16e3e3521.jsonl",
                byteLength: 40_960,
                sha256: "3a5c7e9b1d3f5a7c9e1b3d5f7a9c1e3b5d7f9a1c3e5b7d9f1a3c5e7b9d1f3a5c",
                boundary: .codexFunctionCallOutput(callID: "call_7Q2mXk1")),
            pendingToolCall: nil, pendingApprovals: [],
            worktree: .init(
                path: "/root/f4-spike/work", branch: "nucleic/a4-codex",
                headCommit: "bdc8d7269a0b1c2d3e4f5061728394a5b6c7d8e9",
                uncommittedDigest: "sha256:5e1d3c7a9b0f2e4d6c8a0b2d4f6e8a0c2b4d6f8e0a2c4b6d8f0e2a4c6b8d0f2e"),
            resume: .init(
                model: "gpt-6.1", effort: "medium", autoApprove: true, sandbox: .fullAccess),
            createdAt: createdAt)),
        ("with-approvals", AgentStepCheckpoint(
            sessionID: session, backend: .claudeCode,
            turn: .init(turnIndex: 5, nativeTurnID: nil), stepIndex: 4,
            native: .init(
                backendSessionID: "4b8e2f6a-1c3d-4e5f-8a9b-0c1d2e3f4a5b",
                relativePath: "projects/-Users-dev-proj/4b8e2f6a-1c3d-4e5f-8a9b-0c1d2e3f4a5b.jsonl",
                byteLength: 92_113,
                sha256: "c0ffee00d15ea5e0ba5eba11c0ffee00d15ea5e0ba5eba11c0ffee00d15ea5e0",
                boundary: .claudeDeferMarker(toolUseID: "toolu_01Bash00000000000000000")),
            pendingToolCall: .init(
                toolCallID: "toolu_01Bash00000000000000000", toolName: "Bash",
                input: .object(["command": .string("swift test --filter A4")])),
            pendingApprovals: [
                .init(
                    approvalID: ApprovalID(rawValue: "A11CE000-0000-4000-8000-000000000001"),
                    toolCallID: "toolu_01Bash00000000000000000", toolName: "Bash",
                    input: .object(["command": .string("swift test --filter A4")]),
                    title: "Run swift test --filter A4", createdAt: createdAt),
                .init(
                    approvalID: ApprovalID(rawValue: "A11CE000-0000-4000-8000-000000000002"),
                    toolCallID: nil, toolName: "mcp__nucleic__host_exec",
                    input: .object(["command": .string("make dev")]),
                    title: "Run make dev on the host", createdAt: createdAt),
            ],
            worktree: .init(
                path: "/Users/dev/proj", branch: "main",
                headCommit: "cd8a449c3f0e1d2c3b4a59687766554433221100", uncommittedDigest: nil),
            resume: .init(
                model: "claude-sonnet-5-5", effort: nil, autoApprove: false,
                sandbox: .readOnly),
            createdAt: createdAt)),
    ]

    @Test func checkedInVectorsMatchTheCodec() throws {
        if ProcessInfo.processInfo.environment["NUCLEIC_UPDATE_RUNTIME_CHECKPOINT"] == "1" {
            try FileManager.default.createDirectory(
                at: Self.corpus, withIntermediateDirectories: true)
            for (name, checkpoint) in Self.vectors {
                try ProtocolJSON.encode(checkpoint).write(
                    to: Self.corpus.appendingPathComponent("\(name).json"), options: .atomic)
            }
        }
        for (name, checkpoint) in Self.vectors {
            let expected = try Data(contentsOf: Self.corpus.appendingPathComponent("\(name).json"))
            #expect(try ProtocolJSON.encode(checkpoint) == expected, "fixture drift for \(name)")
            #expect(try ProtocolJSON.decode(AgentStepCheckpoint.self, from: expected) == checkpoint)
        }
    }

    /// The corpus is exactly the vectors above: a stray or missing file fails loudly.
    @Test func corpusHasExactlyThePinnedFiles() throws {
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: Self.corpus.path))
        #expect(names == Set(Self.vectors.map { "\($0.name).json" }))
        #expect(names.count == 4)
    }

    @Test func everyVariantIsCovered() {
        let all = Self.vectors.map(\.checkpoint)
        #expect(all.contains { $0.pendingToolCall == nil && $0.pendingApprovals.isEmpty })
        #expect(all.contains { $0.pendingToolCall != nil })
        #expect(all.contains { !$0.pendingApprovals.isEmpty })
        #expect(Set(all.map(\.backend)) == [.claudeCode, .codex])
        #expect(all.allSatisfy { $0.version == AgentStepCheckpoint.currentVersion })
    }

    @Test func aNewerVersionIsRefused() throws {
        let data = try Data(contentsOf: Self.corpus.appendingPathComponent("minimal.json"))
        guard case .object(var object) = try JSONValue(parsing: data) else {
            Issue.record("vector is not an object")
            return
        }
        object["version"] = .number(Double(AgentStepCheckpoint.currentVersion + 1))
        let newer = Data(JSONValue.object(object).canonicalString().utf8)
        #expect(throws: DecodingError.self) {
            try ProtocolJSON.decode(AgentStepCheckpoint.self, from: newer)
        }
    }

    @Test func anUnknownBoundaryIsRefused() throws {
        let json = #"{"kind":"grokSomething","toolCallID":"x"}"#
        #expect(throws: DecodingError.self) {
            try ProtocolJSON.decode(
                AgentStepCheckpoint.NativeTranscriptPosition.Boundary.self, fromString: json)
        }
    }

    @Test func pendingApprovalCarriesTheRequestFields() {
        let request = ApprovalRequest(
            id: ApprovalID(rawValue: "a"), sessionID: Self.session, toolCallID: "t",
            toolName: "Bash", input: .object(["command": .string("ls")]), title: "Run ls",
            risk: .readOnly, createdAt: Self.createdAt)
        let pending = AgentStepCheckpoint.PendingApproval(request)
        #expect(pending.approvalID == request.id)
        #expect(pending.toolCallID == "t")
        #expect(pending.toolName == "Bash")
        #expect(pending.input == request.input)
        #expect(pending.title == "Run ls")
        #expect(pending.createdAt == Self.createdAt)
    }
}
