import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import Testing

private actor WarmFake: AgentBackendPrewarm {
    static let id: BackendID = .codex
    nonisolated let capabilities = BackendCapabilities(
        interactiveApprovals: false, allowAlwaysScopes: [], canModifyToolInput: false,
        partialMessageStreaming: false, emitsThinking: false, emitsFileChangeEvents: false,
        nativeResume: true, sandboxModes: [], followUpWhileRunning: false)
    var starts = 0
    var discards = 0
    var promotions = 0
    var refreshed = false
    func refresh() { refreshed = true }
    func prewarm(for request: AgentPrewarmRequest) async throws -> AgentPrewarmHandle {
        starts += 1
        await Task.yield()
        return AgentPrewarmHandle(identity: request.identity)
    }
    func promote(_ handle: AgentPrewarmHandle, claimedGeneration: UInt64) throws {
        #expect(refreshed)
        promotions += 1
    }
    func discard(_ handle: AgentPrewarmHandle) { discards += 1 }
    func discardIfIdle(_ handle: AgentPrewarmHandle) { discard(handle) }
    nonisolated func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        .init { $0.finish() }
    }
    nonisolated func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        .init { $0.finish() }
    }
    func send(_ input: AgentInput) {}
    func respond(to approvalID: ApprovalID, _ decision: Decision, by responder: String) {}
    func interrupt() {}
    func shutdown() {}
}

@Suite struct AgentPrewarmPolicyTests {
    private let now = Date(timeIntervalSince1970: 100)
    private func identity() -> AgentPrewarmIdentity {
        .init(sessionID: SessionID(rawValue: "warm"), ownerGeneration: 5,
              workspaceGeneration: 7, transcriptCursor: 20, worktree: "/final",
              nativePath: "/native", nativeRevision: "digest", backendSessionID: "thread")
    }
    private func observation() -> AgentPrewarmObservation {
        .init(identity: identity(), elected: true, materialStagedAtFinalPath: true,
              lastActivity: now)
    }
    private func reconcile(_ policy: AgentPrewarmPolicy, _ fake: WarmFake,
                           _ observations: [AgentPrewarmObservation]) async {
        await policy.reconcile(observations, now: now) { identity in
            (fake, AgentPrewarmRequest(identity: identity, run: RunSpec(
                sessionID: identity.sessionID, worktree: identity.worktree,
                prompt: AgentInput(parts: []), extensions: .init())))
        }
    }

    // MARK: Settle window (B6 §10.9), driven by the `now` each pass is given.

    private func settleReconcile(_ policy: AgentPrewarmPolicy, _ fake: WarmFake,
                                 _ o: AgentPrewarmObservation, at t: TimeInterval) async {
        var o = o
        o.lastActivity = now.addingTimeInterval(t)
        await policy.reconcile([o], now: now.addingTimeInterval(t)) { identity in
            (fake, AgentPrewarmRequest(identity: identity, run: RunSpec(
                sessionID: identity.sessionID, worktree: identity.worktree,
                prompt: AgentInput(parts: []), extensions: .init())))
        }
    }
    private func settlePolicy() -> AgentPrewarmPolicy {
        AgentPrewarmPolicy(configuration: .init(idleBudget: 1000, settleInterval: 10),
                           sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
    }

    @Test func credentialFailureDiscardsAndFallsBackCold() async {
        let policy = AgentPrewarmPolicy()
        let fake = WarmFake()
        await reconcile(policy, fake, [observation()])
        let promoted = await policy.promote(identity(), claimedGeneration: 6) {
            throw AgentPrewarmError.unavailable
        }
        #expect(promoted == nil)
        #expect(await fake.discards == 1)
        #expect(await fake.promotions == 0)
    }

    @Test func demotionDuringPreparationCannotResurrectAProcess() async {
        let policy = AgentPrewarmPolicy()
        let fake = WarmFake()
        let (entered, entering) = AsyncStream<Void>.makeStream()
        let (release, releasing) = AsyncStream<Void>.makeStream()
        let o = observation()
        let pass = Task {
            await policy.reconcile([o], now: now) { identity in
                entering.yield(())
                for await _ in release { break }
                return (fake, AgentPrewarmRequest(identity: identity, run: RunSpec(
                    sessionID: identity.sessionID, worktree: identity.worktree,
                    prompt: AgentInput(parts: []), extensions: .init())))
            }
        }
        for await _ in entered { break }
        await policy.reconcile([], now: now) { _ in nil }
        releasing.yield(())
        releasing.finish()
        entering.finish()
        await pass.value
        #expect(await fake.starts == 0)
    }
}
