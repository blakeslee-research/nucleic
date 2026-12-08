import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// Whether the knowledge quartet is actually *reachable* by an agent — the two places the
/// wiring can be silently lost after it has been correctly built.
///
/// `KnowledgeWiringTests` covers the bridge itself (each closure reaches the store, the digest
/// renders). What is under test here is exposure:
///
/// 1. **Allowlist parity across `--resume`.** The tools are pre-allowed, so a name missing from
///    `--allowedTools` disables them just as thoroughly as an unregistered handler — and the CLI
///    does not persist `--allowedTools` across `--resume`, so the resumed turn has to re-yield all
///    four names or the tools work exactly once, on turn 1, and then quietly stop.
/// 2. **Relaunch.** A session gets its wiring at creation *and* every time the app rebuilds its
///    controller from the transcript. Losing the second path costs every session the graph the
///    moment Nucleic restarts, which is most of a project's life.
@Suite("Knowledge exposure — allowlist parity and relaunch wiring", .serialized,
       .isolatedContainerSettings)
@MainActor
struct KnowledgeExposureTests {
    /// The four qualified names that must appear in `--allowedTools` whenever a run has handlers.
    private static let qualifiedNames = [
        MCPApprovalServer.qualifiedKnowledgeSearchToolName,
        MCPApprovalServer.qualifiedKnowledgeGetToolName,
        MCPApprovalServer.qualifiedKnowledgeAddToolName,
        MCPApprovalServer.qualifiedKnowledgeEditToolName,
    ]

    private static func handlers() throws -> KnowledgeToolHandlers {
        let store = try KnowledgeStore.inMemory()
        return KnowledgeWiring.handlers(
            resolveStore: { store }, sessionID: SessionID(rawValue: "exposure"))
    }

    // MARK: - GAP A: the allowlist is re-yielded on every resumed turn

    /// The start path: handlers on the `RunSpec` put all four names in the launch allowlist.
    @Test func aRunWithHandlersPreAllowsTheQuartet() throws {
        let run = RunSpec(
            sessionID: SessionID(rawValue: "run-with-knowledge"), worktree: "/repo",
            prompt: AgentInput(parts: []), knowledge: try Self.handlers())

        #expect(ClaudeCodeBackend.knowledgeAllowedToolNames(for: run) == Self.qualifiedNames)
    }

    // MARK: - GAP B: a relaunched session still has the graph

}
