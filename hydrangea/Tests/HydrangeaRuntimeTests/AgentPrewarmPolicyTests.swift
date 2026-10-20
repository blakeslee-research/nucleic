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

    @Test func electedAndStagedOnly() async {
        let policy = AgentPrewarmPolicy()
        let fake = WarmFake()
        var o = observation()
        o.elected = false
        await reconcile(policy, fake, [o])
        o.elected = true; o.materialStagedAtFinalPath = false
        await reconcile(policy, fake, [o])
        #expect(await fake.starts == 0)
        o.materialStagedAtFinalPath = true
        await reconcile(policy, fake, [o])
        #expect(await fake.starts == 1)
    }

    @Test func duplicateStartsAndClaimRefresh() async {
        let policy = AgentPrewarmPolicy()
        let fake = WarmFake()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { await reconcile(policy, fake, [observation()]) } }
        }
        #expect(await fake.starts == 1)
        let wrongClaim = await policy.promote(identity(), claimedGeneration: 5) { await fake.refresh() }
        #expect(wrongClaim == nil)
        #expect(await fake.refreshed == false)
        let promoted = await policy.promote(identity(), claimedGeneration: 6) { await fake.refresh() }
        #expect(promoted != nil)
        #expect(await fake.promotions == 1)
        await reconcile(policy, fake, [observation()])
        #expect(await fake.starts == 1)
        let again = await policy.promote(identity(), claimedGeneration: 6) { await fake.refresh() }
        #expect(again == nil)
    }

    @Test(arguments: 0..<5) func demotionOptOutLossAndIdleTearDown(reason: Int) async {
        let policy = AgentPrewarmPolicy(configuration: .init(idleBudget: 10))
        let fake = WarmFake()
        var o = observation()
        await reconcile(policy, fake, [o])
        switch reason {
        case 0: o.elected = false
        case 1: o.optedOut = true
        case 2: o.standbyPresent = false
        default: o.lastActivity = now.addingTimeInterval(-10)
        }
        await reconcile(policy, fake, reason == 4 ? [] : [o])
        await reconcile(policy, fake, reason == 4 ? [] : [o])
        #expect(await fake.discards == 1)
        #expect(await fake.starts == 1)
    }

    @Test(arguments: 0..<4) func changedMaterialCannotReuse(field: Int) async {
        let policy = AgentPrewarmPolicy(configuration: .init(settleInterval: 0))
        let fake = WarmFake()
        var o = observation()
        await reconcile(policy, fake, [o])
        switch field {
        case 0: o.identity.workspaceGeneration += 1
        case 1: o.identity.transcriptCursor += 1
        case 2: o.identity.nativeRevision = "new"
        default: o.identity.worktree = "/moved"
        }
        await reconcile(policy, fake, [o])
        #expect(await fake.discards == 1)
        #expect(await fake.starts == 2)
        let stale = await policy.promote(identity(), claimedGeneration: 6) { await fake.refresh() }
        #expect(stale == nil)
    }

    /// B6 slice 2: material staged at the final path reads the same on every pass while the lane
    /// is still, so one process stays warm; the lane applying more (its cursor) is new material,
    /// and the promotion after the claim hands back that very warm backend.
    @Test func stagedMaterialStaysWarmAcrossPassesUntilTheLaneMoves() async throws {
        let policy = AgentPrewarmPolicy(configuration: .init(settleInterval: 0))
        let fake = WarmFake()
        var o = observation()
        o.identity.laneCursor = 41
        for _ in 0..<3 { await reconcile(policy, fake, [o]) }
        #expect(await fake.starts == 1)
        #expect(await fake.discards == 0)
        o.identity.laneCursor = 42
        await reconcile(policy, fake, [o])
        #expect(await fake.discards == 1)
        #expect(await fake.starts == 2)
        let warm = try #require(
            await policy.promote(o.identity, claimedGeneration: 6) { await fake.refresh() })
        // Compared outside the macro: Swift 6.3 crashes lowering `===` on an actor inside it.
        let reused = ObjectIdentifier(warm as AnyObject) == ObjectIdentifier(fake)
        #expect(reused)
        #expect(await fake.promotions == 1)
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

    @Test func rapidChangesProduceOneReplacementAfterTheWindow() async {
        let policy = settlePolicy()
        let fake = WarmFake()
        var o = observation()
        await settleReconcile(policy, fake, o, at: 0)
        #expect(await fake.starts == 1)
        for i in 1...10 {
            o.identity.laneCursor = UInt64(100 + i)
            await settleReconcile(policy, fake, o, at: Double(i))
        }
        #expect(await fake.starts == 1)
        #expect(await fake.discards == 0)
        // Held still for 10 s since the last change at t=10.
        await settleReconcile(policy, fake, o, at: 19)
        #expect(await fake.starts == 1)
        await settleReconcile(policy, fake, o, at: 20)
        #expect(await fake.starts == 2)
        #expect(await fake.discards == 1)
    }

    @Test func windowResetsOnEveryChange() async {
        let policy = settlePolicy()
        let fake = WarmFake()
        var o = observation()
        await settleReconcile(policy, fake, o, at: 0)
        o.identity.laneCursor = 1
        await settleReconcile(policy, fake, o, at: 1)
        o.identity.laneCursor = 2
        await settleReconcile(policy, fake, o, at: 9)
        await settleReconcile(policy, fake, o, at: 12)   // 3 s since the last change
        #expect(await fake.starts == 1)
        await settleReconcile(policy, fake, o, at: 19)
        #expect(await fake.starts == 2)
        // A replacement restarts the clock: the next change waits a full interval again.
        o.identity.laneCursor = 3
        await settleReconcile(policy, fake, o, at: 20)
        await settleReconcile(policy, fake, o, at: 29)
        #expect(await fake.starts == 2)
        await settleReconcile(policy, fake, o, at: 30)
        #expect(await fake.starts == 3)
    }

    @Test func promotionMidWindowWithStaleIdentityGoesCold() async {
        let policy = settlePolicy()
        let fake = WarmFake()
        var o = observation()
        await settleReconcile(policy, fake, o, at: 0)
        o.identity.laneCursor = 7
        await settleReconcile(policy, fake, o, at: 1)
        let promoted = await policy.promote(o.identity, claimedGeneration: 6) { await fake.refresh() }
        #expect(promoted == nil)
        #expect(await fake.promotions == 0)
        #expect(await fake.refreshed == false)
    }

    @Test func promotionMidWindowWithMatchingIdentityReusesTheProcess() async throws {
        let policy = settlePolicy()
        let fake = WarmFake()
        var o = observation()
        await settleReconcile(policy, fake, o, at: 0)
        let warm = o.identity
        o.identity.laneCursor = 7
        await settleReconcile(policy, fake, o, at: 1)
        let promoted = try #require(
            await policy.promote(warm, claimedGeneration: 6) { await fake.refresh() })
        let reused = ObjectIdentifier(promoted as AnyObject) == ObjectIdentifier(fake)
        #expect(reused)
        #expect(await fake.promotions == 1)
        #expect(await fake.starts == 1)
    }

    @Test func demotionMidWindowTearsDown() async {
        let policy = settlePolicy()
        let fake = WarmFake()
        var o = observation()
        await settleReconcile(policy, fake, o, at: 0)
        o.identity.laneCursor = 7
        await settleReconcile(policy, fake, o, at: 1)
        o.elected = false
        await settleReconcile(policy, fake, o, at: 2)
        #expect(await fake.discards == 1)
        // Re-election later starts from a fresh window state, not a stale one.
        o.elected = true
        await settleReconcile(policy, fake, o, at: 3)
        #expect(await fake.starts == 2)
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

    @Test func firstInputRequiresClaimAndIsSingleUse() async throws {
        let gate = AgentPrewarmGate()
        let run = RunSpec(sessionID: identity().sessionID, worktree: "/final",
                          prompt: AgentInput(text: "continue"), extensions: .init())
        let held = Task { try await gate.holdFirstInput() }
        try await gate.waitUntilReady()
        await #expect(throws: AgentPrewarmError.self) { try await gate.release(with: run) }
        try await gate.authorize()
        try await gate.release(with: run)
        #expect(try await held.value.prompt.plainText == "continue")
        #expect(await gate.discardIfUnreleased() == false)
        await #expect(throws: AgentPrewarmError.self) { try await gate.release(with: run) }
    }

    @Test func idleTimerDiscardsWithoutAnotherObservationPass() async {
        // Inject elapsed time rather than sleeping for the production budget.
        let policy = AgentPrewarmPolicy(sleep: { _ in })
        let fake = WarmFake()
        await reconcile(policy, fake, [observation()])
        for _ in 0..<100 where await fake.discards == 0 { await Task.yield() }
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
