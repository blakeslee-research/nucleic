import Foundation
import Testing

import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime

@testable import HydrangeaPluginCodex

/// h3-sdk-fix-5-q2, item 6: the plugin's three functions that join a Codex home with a relative path a peer's
/// checkpoint can carry (`CodexAppServerBackend.stagedRolloutPlacement`, `CodexStepBoundary.localRolloutPath`,
/// `CodexStepBoundary.resumePlan`) accept only the shape Codex writes, judged by bytes (`CodexStepBoundary.rolloutShape`,
/// the app's `CodexRolloutPath.parse`). Before this round `stagedRolloutPlacement` cut the path at `Character`s, and
/// `localRolloutPath`/`resumePlan` did not check it at all: the climbing input below passed and joined to a path outside
/// the home (`/h/codex` + it standardizes to `/rollout-….jsonl`, measured with a stand-alone copy of the old code).
@Suite struct CodexRolloutPathRoundFiveTests {
    private static let thread = "01a11dc6-5adf-7b42-be22-7ed16e3e3521"
    private static let name = "rollout-2026-10-08T23-08-21-\(thread).jsonl"
    private static let honest = "sessions/2026/10/08/\(name)"
    private static let session = SessionID(rawValue: "codex-rollout-path-session")

    /// `sessions/` + (`../` U+0301 `q` U+0600 `/..` `/`)⁴ + a rollout name: to Swift's `Character` split every
    /// `/` U+0301 and U+0600 `/` is one cluster, so no piece was `..`; the kernel's bytes climb four levels out.
    private static let climbing = "sessions/" + String(repeating: "../\u{301}q\u{600}/../", count: 4) + name
    /// A `/` followed by a combining mark, and one preceded by a prepended-class code point.
    private static let hiddenAfter = "sessions/2026/10/\u{301}08/\(name)"
    private static let hiddenBefore = "sessions/2026/10\u{600}/08/\(name)"
    private static let withNUL = "sessions/2026/10/08/rollout-2026-10-08T23-08-21-\(thread)\u{0}.jsonl"
    private static let overLong = "sessions/2026/10/08/" + String(repeating: "a", count: 200) + "/" + name

    private static var refusedInputs: [String] {
        [climbing, hiddenAfter, hiddenBefore, withNUL, overLong,
         "sessions/../\(name)", "sessions/2026/10/08/../\(name)", "sessions/2026/10/08//\(name)",
         "/\(honest)", "\(honest)/", "sessions/2026/10/08/rollout-x-\(thread).jsonl"]
    }

    private static func checkpoint(relativePath: String?) -> AgentStepCheckpoint {
        AgentStepCheckpoint(
            sessionID: session, backend: .codex,
            turn: .init(turnIndex: nil, nativeTurnID: "turn-1"), stepIndex: 1,
            native: .init(
                backendSessionID: thread, relativePath: relativePath, byteLength: nil, sha256: nil,
                boundary: .codexFunctionCallOutput(callID: "call_1")),
            pendingToolCall: nil, pendingApprovals: [],
            worktree: .init(path: "/w", branch: nil, headCommit: nil, uncommittedDigest: nil),
            resume: .init(model: "gpt-fake", effort: nil, autoApprove: false, sandbox: nil),
            createdAt: Date(timeIntervalSinceReferenceDate: 813_000_000))
    }

    private static func spec() -> ResumeSpec {
        ResumeSpec(
            sessionID: session, backendSessionID: thread, worktree: "/w", prompt: nil, model: "gpt-fake",
            fork: false, extensions: RunExtensions())
    }

    /// Fails before: `resumePlan` accepted any relative path (with no rollout located it was never looked at).
    @Test func resumeRefusesACheckpointWhosePathCodexDoesNotWrite() throws {
        let plan = try CodexStepBoundary.resumePlan(
            checkpoint: Self.checkpoint(relativePath: Self.honest), spec: Self.spec(), rolloutPath: nil)
        #expect(plan.threadID == Self.thread)
        _ = try CodexStepBoundary.resumePlan(
            checkpoint: Self.checkpoint(relativePath: nil), spec: Self.spec(), rolloutPath: nil)
        for input in Self.refusedInputs {
            #expect(throws: StepResumeError.rolloutMissing(path: HydrangeaPathBytes.printable(input))) {
                _ = try CodexStepBoundary.resumePlan(
                    checkpoint: Self.checkpoint(relativePath: input), spec: Self.spec(), rolloutPath: nil)
            }
        }
    }
}
