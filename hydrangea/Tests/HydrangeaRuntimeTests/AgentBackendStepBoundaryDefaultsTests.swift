import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import Testing

/// A backend that implements only the required surface. The step-boundary members (A4/A5) must
/// default to "unsupported", so a plugin that never heard of them neither claims a live move nor
/// crashes when the host asks.
private struct PlainBackend: AgentBackend {
    static let id: BackendID = .acp

    var capabilities: BackendCapabilities {
        BackendCapabilities(
            interactiveApprovals: false, allowAlwaysScopes: [], canModifyToolInput: false,
            partialMessageStreaming: false, emitsThinking: false, emitsFileChangeEvents: false,
            nativeResume: false, sandboxModes: [.readOnly], followUpWhileRunning: false)
    }

    func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func send(_ input: AgentInput) async throws { throw BackendError.notRunning }

    func respond(to approvalID: ApprovalID, _ decision: Decision, by responder: String)
        async throws
    {
        throw BackendError.unsupported("approvals")
    }

    func interrupt() async {}
    func shutdown() async {}
}

@Suite struct AgentBackendStepBoundaryDefaultsTests {
    private static let checkpoint = AgentStepCheckpoint(
        sessionID: SessionID(rawValue: "s"), backend: .claudeCode,
        turn: .init(turnIndex: nil, nativeTurnID: nil), stepIndex: 1,
        native: .init(
            backendSessionID: "native-1", relativePath: nil, byteLength: nil, sha256: nil,
            boundary: .claudeDeferMarker(toolUseID: "toolu_1")),
        pendingToolCall: nil, pendingApprovals: [],
        worktree: .init(path: "/wt", branch: nil, headCommit: nil, uncommittedDigest: nil),
        resume: .init(model: nil, effort: nil, autoApprove: false, sandbox: nil),
        createdAt: Date(timeIntervalSinceReferenceDate: 0))

    @Test func stepBoundariesAreUnsupportedByDefault() async {
        let backend = PlainBackend()
        #expect(!backend.supportsStepBoundaries)
        do {
            _ = try await backend.pauseAtNextStep()
            Issue.record("pause should be unsupported")
        } catch BackendError.unsupported {
        } catch {
            Issue.record("wrong error \(error)")
        }
    }

    @Test func resumeAtACheckpointFinishesWithUnsupportedAndNoEvents() async {
        let spec = ResumeSpec(
            sessionID: SessionID(rawValue: "s"), backendSessionID: "native-1", worktree: "/wt",
            extensions: RunExtensions())
        var events = 0
        do {
            for try await _ in PlainBackend().resume(at: Self.checkpoint, spec: spec) {
                events += 1
            }
            Issue.record("resume should throw")
        } catch BackendError.unsupported(let reason) {
            #expect(reason.contains("cannot resume at a step checkpoint"))
        } catch {
            Issue.record("wrong error \(error)")
        }
        #expect(events == 0)
    }
}
