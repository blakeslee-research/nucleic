import Foundation
import Testing

@testable import NucleicCore

/// Stands in for the AFM lane on the reply path. It counts, because several of these tests turn
/// on *which* lanes were asked rather than only on what came back — "the cloud was skipped" and
/// "the cloud out-voted" are the difference between prose that left the machine and prose that
/// didn't.
private final class ReplyIntelligence: IntelligenceProviding, @unchecked Sendable {
    let verdict: PurposeVerdict?
    let calls = LockedBox(0)

    init(verdict: PurposeVerdict?) { self.verdict = verdict }

    func summarize(session: Session, events: [AgentEvent]) async -> String { "" }
    func sessionName(fromFirstMessage message: String) async -> String? { nil }

    func classifyReplyPurpose(reply: String) async -> PurposeVerdict? {
        calls.set(calls.get() + 1)
        return verdict
    }
}

/// A keyword-backed stand-in for the AFM lane, for the fixture and end-to-end suites only: it lets
/// those cases go on testing `select`'s combination rules and the turn-end wiring in a process where
/// no model exists. The production lane deliberately has no such fallback.
private struct KeywordReplyIntelligence: IntelligenceProviding {
    func summarize(session: Session, events: [AgentEvent]) async -> String { "" }
    func sessionName(fromFirstMessage message: String) async -> String? { nil }
    func classifyReplyPurpose(reply: String) async -> PurposeVerdict? {
        HeuristicPurposeClassifier.classify(reply)
    }
}

private enum ContextSwitchFixtures {
    struct Turn: Decodable {
        var name: String
        var routedPurpose: String
        var prompt: String
        var reply: String
        var expectedPurpose: String?
    }

    /// One case of the prose-extraction contract shared with the training pipeline.
    struct Prose: Decodable {
        var name: String
        var reply: String
        var characterLimit: Int
        var expectedProse: String?
        var expectedEndsInQuestion: Bool
    }

    static func turns() throws -> [Turn] {
        try decode("context-switch-turns")
    }

    static func prose() throws -> [Prose] {
        try decode("context-switch-prose")
    }

    private static func decode<T: Decodable>(_ resource: String) throws -> [T] {
        guard let url = Bundle.module.url(
            forResource: resource, withExtension: "json", subdirectory: "Fixtures")
        else { fatalError("missing fixture \(resource).json") }
        return try JSONDecoder().decode([T].self, from: Data(contentsOf: url))
    }
}

@Suite("Context Switch — offer policy")
struct ContextSwitchTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func session(
        id: SessionID = .generate(), status: SessionStatus = .awaitingInput,
        backend: BackendID = .codex, model: String? = "gpt-6.1-sol",
        effort: String? = "xhigh", purpose: PromptPurpose? = .backendImpl,
        level: IntelligenceLevel? = .deep
    ) -> Session {
        Session(
            id: id, projectID: .generate(), backend: backend,
            title: "Context switch test", status: status, model: model, effort: effort,
            routedPurpose: purpose?.rawValue, routedLevel: level?.rawValue,
            routedReason: purpose.map { "\($0.displayName) · \((level ?? .balanced).displayName)" },
            transcriptPath: "/tmp/context-switch-test.jsonl",
            createdAt: now, updatedAt: now)
    }

    private func routing(
        connected: Set<BackendID> = [.claudeCode],
        limits: IntelligenceRouter.Limits = .init(),
        fallbackModel: String = "claude-opus-5-5", fallbackEffort: String = "high"
    ) -> ContextSwitchRoutingContext {
        ContextSwitchRoutingContext(
            connected: connected, limits: limits,
            fallbackModel: fallbackModel, fallbackEffort: fallbackEffort)
    }

    private func verdict(
        _ purpose: PromptPurpose = .frontendImpl,
        confidence: PurposeVerdict.Confidence = .high
    ) -> PurposeVerdict {
        PurposeVerdict(
            purpose: purpose, confidence: confidence, source: .heuristic,
            reason: "test signal")
    }

    private func evaluate(
        _ session: Session, verdict: PurposeVerdict? = nil,
        routing: ContextSwitchRoutingContext? = nil,
        throttle: ContextSwitchThrottle = .init(), enabled: Bool = true,
        controllerIsIdle: Bool = true, hasPendingApproval: Bool = false,
        currentUserTurn: UInt64 = 4
    ) -> ContextSwitchEvaluation {
        ContextSwitchEvaluator.evaluate(
            session: session, verdict: verdict ?? self.verdict(),
            trigger: .draft("Build the settings screen and SwiftUI toolbar"),
            routing: routing ?? self.routing(), throttle: throttle,
            currentUserTurn: currentUserTurn, now: now, enabled: enabled,
            controllerIsIdle: controllerIsIdle, hasPendingApproval: hasPendingApproval,
            offerID: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!)
    }

    private func offered(_ evaluation: ContextSwitchEvaluation) -> ContextSwitchOffer? {
        guard case .offer(let offer) = evaluation else { return nil }
        return offer
    }

    @Test func highConfidenceDriftResolvesAcrossBackendLanes() throws {
        let chat = session()
        let offer = try #require(offered(evaluate(chat)))

        #expect(offer.sessionID == chat.id)
        #expect(offer.fromPurpose == .backendImpl)
        #expect(offer.toPurpose == .frontendImpl)
        #expect(offer.level == .deep)
        #expect(offer.resolution.model == "claude-sonnet-5-5")
        #expect(offer.resolution.effort == "xhigh")
        #expect(offer.targetBackend == .claudeCode)
        #expect(offer.phase == .offered)
        #expect(offer.identity == .init(toPurpose: .frontendImpl, model: "claude-sonnet-5-5"))
        #expect(offer.verdict.reason == "test signal")
        #expect(offer.trigger == .draft("Build the settings screen and SwiftUI toolbar"))
    }

    @Test func preflightRejectsEveryIneligibleSessionShape() {
        var manual = session()
        manual.routedPurpose = nil
        manual.routedLevel = nil
        manual.routedReason = nil
        #expect(ContextSwitchEvaluator.preflight(
            session: manual, enabled: true, controllerIsIdle: true,
            hasPendingApproval: false) == .missingRoutingNote)

        var orchestra = session()
        orchestra.effort = OrchestrationMode.effortSentinel
        #expect(ContextSwitchEvaluator.preflight(
            session: orchestra, enabled: true, controllerIsIdle: true,
            hasPendingApproval: false) == .orchestra)

        var child = session()
        child.spawnedBySessionID = .generate()
        #expect(ContextSwitchEvaluator.preflight(
            session: child, enabled: true, controllerIsIdle: true,
            hasPendingApproval: false) == .spawnedSession)

        #expect(ContextSwitchEvaluator.preflight(
            session: session(status: .running), enabled: true, controllerIsIdle: true,
            hasPendingApproval: false) == .sessionBusy)
        #expect(ContextSwitchEvaluator.preflight(
            session: session(), enabled: true, controllerIsIdle: false,
            hasPendingApproval: false) == .sessionBusy)
        #expect(ContextSwitchEvaluator.preflight(
            session: session(status: .finished), enabled: true, controllerIsIdle: true,
            hasPendingApproval: false) == .sessionNotAwaitingInput(status: .finished))
        #expect(ContextSwitchEvaluator.preflight(
            session: session(), enabled: true, controllerIsIdle: true,
            hasPendingApproval: true) == .pendingApproval)

        var muted = session()
        muted.contextSwitchMuted = true
        #expect(ContextSwitchEvaluator.preflight(
            session: muted, enabled: true, controllerIsIdle: true,
            hasPendingApproval: false) == .muted)
        #expect(ContextSwitchEvaluator.preflight(
            session: session(), enabled: false, controllerIsIdle: true,
            hasPendingApproval: false) == .featureDisabled)
    }

    @Test func onlyHighClassifiableDivergenceCanOffer() {
        let chat = session()
        #expect(evaluate(chat, verdict: verdict(confidence: .medium))
            == .ineligible(.insufficientConfidence))
        #expect(evaluate(chat, verdict: verdict(.general))
            == .ineligible(.unclassifiablePurpose))
        #expect(evaluate(chat, verdict: verdict(.backendImpl))
            == .ineligible(.target(.samePurpose)))
    }

    @Test func acceptTimeResolutionUsesTheLatestProviderState() throws {
        let chat = session(model: "gpt-6-astra")
        let initial = ContextSwitchTargetResolver.resolve(
            session: chat, detectedPurpose: .frontendImpl,
            routing: routing(connected: [.claudeCode]))
        let initialTarget = try initial.get()
        #expect(initialTarget.backend == .claudeCode)
        #expect(initialTarget.resolution.model == "claude-sonnet-5-5")

        let movedQuota = ContextSwitchTargetResolver.resolve(
            session: chat, detectedPurpose: .frontendImpl,
            routing: routing(
                connected: [.codex], fallbackModel: "gpt-6.1-sol",
                fallbackEffort: "xhigh"))
        guard case .failure(.sameModel) = movedQuota else {
            Issue.record("accept-time resolution should reject the now-redundant switch")
            return
        }
    }

    @Test func throttleIsIdentityAndSessionScoped() throws {
        let firstSession = session()
        let offer = try #require(offered(evaluate(firstSession)))
        let otherIdentity = ContextSwitchOffer.Identity(
            toPurpose: .writing, model: offer.resolution.model)
        let otherSession = SessionID.generate()
        var throttle = ContextSwitchThrottle()
        throttle.decline(offer, atUserTurn: 1, now: now)

        #expect(throttle.isSuppressed(offer, atUserTurn: 1, now: now))
        #expect(!throttle.isSuppressed(
            sessionID: firstSession.id, identity: otherIdentity,
            atUserTurn: 1, now: now))
        #expect(!throttle.isSuppressed(
            sessionID: otherSession, identity: offer.identity,
            atUserTurn: 1, now: now))

        let reevaluated = evaluate(
            firstSession, throttle: throttle, currentUserTurn: 1)
        #expect(reevaluated == .ineligible(.cooldown))
    }

    @Test func turnRuleMakesPromptWinAndRejectsContradictoryOrQuestionReplies() {
        let routed = verdict(.backendImpl)
        let frontend = verdict(.frontendImpl)
        let writing = verdict(.writing)

        #expect(ContextSwitchTurnVerdict.select(
            prompt: frontend, reply: writing, routedPurpose: .backendImpl,
            replyEndsInQuestion: false)?.purpose == .frontendImpl)
        #expect(ContextSwitchTurnVerdict.select(
            prompt: routed, reply: frontend, routedPurpose: .backendImpl,
            replyEndsInQuestion: false)?.purpose == .frontendImpl)
        #expect(ContextSwitchTurnVerdict.select(
            prompt: PurposeVerdict(
                purpose: .review, confidence: .medium, source: .custom, reason: "review"),
            reply: frontend, routedPurpose: .backendImpl,
            replyEndsInQuestion: false) == nil)
        #expect(ContextSwitchTurnVerdict.select(
            prompt: routed, reply: frontend, routedPurpose: .backendImpl,
            replyEndsInQuestion: true) == nil)
        #expect(ContextSwitchTurnVerdict.select(
            prompt: routed, reply: verdict(.frontendImpl, confidence: .medium),
            routedPurpose: .backendImpl, replyEndsInQuestion: false) == nil)
    }

    /// The assistant-prose training slice extracts its student text with a Python port of
    /// `contextSwitchReplyProse` (`ml/purpose-classifier/prose_extract.py`), so that the
    /// classifier is trained on exactly the text the runtime hands it. This fixture is the
    /// contract between the two: `tests/test_prose_extract.py` asserts the same file.
    @Test func replyProseMatchesTheSharedParityFixture() throws {
        let cases = try ContextSwitchFixtures.prose()
        #expect(!cases.isEmpty)
        for fixture in cases {
            let prose = HeuristicSummary.contextSwitchReplyProse(
                fixture.reply, characterLimit: fixture.characterLimit)
            #expect(prose == fixture.expectedProse, "fixture: \(fixture.name)")
            #expect(
                (prose?.hasSuffix("?") == true) == fixture.expectedEndsInQuestion,
                "fixture: \(fixture.name)")
            if let prose {
                #expect(prose.count <= fixture.characterLimit, "fixture: \(fixture.name)")
            }
        }
    }

    // MARK: Reply lane

    /// Long enough to clear `minReplyLength`, and shaped like the drift the lane exists to catch:
    /// backend work reported finished, frontend work announced next.
    private static let driftingReply =
        "The rate limiter is in and every test passes. "
        + "Next I will build the settings screen and its toolbar."

    private func afm(
        _ purpose: PromptPurpose, _ confidence: PurposeVerdict.Confidence
    ) -> PurposeVerdict {
        PurposeVerdict(
            purpose: purpose, confidence: confidence, source: .afm, reason: "afm")
    }

    private func cloudVerdict(_ purpose: PromptPurpose) -> PurposeVerdict {
        PurposeVerdict(
            purpose: purpose, confidence: .high, source: .cloud,
            reason: "claude-haiku-5-5: cloud")
    }

    /// A LOW verdict survives for the diagnostics trail when there is no cloud lane behind it,
    /// but `select` requires HIGH — so it can never turn into an offer on its own.
    @Test func lowAFMVerdictSurvivesWithoutEverOfferingASwitch() async {
        let intelligence = ReplyIntelligence(verdict: afm(.frontendImpl, .low))
        let result = await ContextSwitchReplyClassifier.classify(
            Self.driftingReply, intelligence: intelligence, cloud: nil)
        #expect(result?.confidence == .low)
        #expect(
            ContextSwitchTurnVerdict.select(
                prompt: verdict(.backendImpl), reply: result,
                routedPurpose: .backendImpl, replyEndsInQuestion: false) == nil)
    }

    /// The regression guard for the whole change: purpose-lite is trained on short user prompts
    /// and the keyword heuristic reads the work an agent just *finished*, so neither may answer
    /// on the reply path. `ContextSwitchReplyClassifier` takes no `PurposeModelClassifying` at
    /// all — this pins the behavioral half: prose the prompt lane would label HIGH from keywords
    /// alone yields no reply verdict once the model lanes are gone.
    @Test func replyLaneNeverFallsBackToKeywordsOrTheBundledModel() async {
        let finishedBackendWork =
            "I finished the API endpoint, the database schema, and the server-side "
            + "migration, and every backend test now passes."
        let asPrompt = await ContextSwitchPurposeClassifier.classify(
            finishedBackendWork, modelClassifier: nil)
        #expect(asPrompt.purpose == .backendImpl)
        #expect(asPrompt.confidence == .high)

        let asReply = await ContextSwitchReplyClassifier.classify(
            finishedBackendWork, intelligence: nil, cloud: nil)
        #expect(asReply == nil)
    }

    @Test func settledTurnFixturesExercisePromptReplyAndCodeRules() async throws {
        // These four fixtures exist to exercise `select`'s combination rules — prompt-wins,
        // question-suppression, code-stripping — not the classifier. The reply lane is AFM plus
        // an opt-in cloud model, neither of which exists in a test process, so a stand-in stands
        // where AFM would: keyword-backed, purely so the fixtures keep producing a reply verdict
        // to combine. It is *not* a heuristic fallback sneaking back into the lane — see
        // `replyLaneNeverFallsBackToKeywordsOrTheBundledModel`, which pins the real behavior.
        let stubbedAFM = KeywordReplyIntelligence()
        for fixture in try ContextSwitchFixtures.turns() {
            let routed = try #require(PromptPurpose(rawValue: fixture.routedPurpose))
            let prose = HeuristicSummary.contextSwitchReplyProse(fixture.reply)
            let prompt = await ContextSwitchPurposeClassifier.classify(
                fixture.prompt, modelClassifier: nil)
            let reply: PurposeVerdict?
            if let prose {
                reply = await ContextSwitchReplyClassifier.classify(
                    prose, intelligence: stubbedAFM, cloud: nil)
            } else {
                reply = nil
            }
            let selected = ContextSwitchTurnVerdict.select(
                prompt: prompt, reply: reply, routedPurpose: routed,
                replyEndsInQuestion: prose?.hasSuffix("?") == true)
            #expect(
                selected?.purpose.rawValue == fixture.expectedPurpose,
                "fixture: \(fixture.name)")
        }
    }
}

@MainActor
@Suite(
    "Context Switch — AppStore turn-end hook", .serialized,
    .isolatedContainerSettings)
struct ContextSwitchAppStoreTests {
    @Test(.timeLimit(.minutes(1)))
    func settledTurnPublishesOfferForItsSession() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = repo.root
        let transcripts = URL(fileURLWithPath: repo.container)
            .appendingPathComponent("transcripts")
        let now: @Sendable () -> Date = {
            Date(timeIntervalSince1970: 1_800_000_000)
        }
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: now),
            transcriptsDir: transcripts,
            now: now
        ) { _ in
            ScriptedBackend { emitter, _ in
                emitter.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "context-switch-source", model: "gpt-6.1-sol",
                    cwd: root, toolNames: [])))
                emitter.emit(.assistantText(TextChunk(
                    messageID: "reply",
                    text: "The API endpoint is complete. Next I will build the SwiftUI settings "
                        + "screen, toolbar, and view layout.",
                    isPartial: false)))
                emitter.emit(.turnCompleted(TurnCompleted(
                    stopReason: "end_turn", usage: nil)))
                emitter.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        store.contextSwitchEnabled = true
        store.defaultModel = "claude-opus-5-5"
        store.defaultEffort = "high"
        // The reply half of the turn-end watcher runs on AFM, which no test process has. Standing in
        // for it keeps this test about the wiring — schedule, classify, publish a card for the right
        // session — rather than about which lane answered.
        store.intelligence = KeywordReplyIntelligence()

        let project = try #require(await store.addProject(
            name: "context-switch", rootPath: root, defaultBranch: "main"))
        let sessionID = try await store.createSession(
            in: project, title: "backend work",
            prompt: "Finish the API endpoint and database schema",
            model: "gpt-6.1-sol", effort: "xhigh",
            routing: RoutingNote(
                purpose: .backendImpl, level: .deep, reason: "Backend · Deep"),
            useWorktree: false)
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        let offer = try #require(store.contextSwitchOffer(for: sessionID))
        #expect(store.openContextSwitchOffer?.id == offer.id)
        #expect(offer.fromPurpose == .backendImpl)
        #expect(offer.toPurpose == .frontendImpl)
        #expect(offer.resolution.model == "claude-opus-5-5")
        guard case .turnEnd(let seq) = offer.trigger else {
            Issue.record("turn-end hook produced a draft offer")
            return
        }
        #expect(seq > 0)

        let draft = "Build the SwiftUI settings screen, toolbar, and responsive view layout"
        let draftVerdict = PurposeVerdict(
            purpose: .frontendImpl, confidence: .high, source: .heuristic,
            reason: "draft UI signal")
        await store.contextSwitchDraftChanged(draft, verdict: draftVerdict, for: sessionID)
        let refreshed = try #require(store.contextSwitchOffer(for: sessionID))
        #expect(refreshed.id == offer.id)  // same identity refreshes without card churn
        #expect(refreshed.trigger == .draft(draft))
        #expect(refreshed.verdict == draftVerdict)

        let routedVerdict = PurposeVerdict(
            purpose: .backendImpl, confidence: .high, source: .heuristic,
            reason: "returned to the routed work")
        await store.contextSwitchDraftChanged(
            "Continue implementing the API endpoint and database schema",
            verdict: routedVerdict,
            for: sessionID)
        #expect(store.contextSwitchOffer(for: sessionID) == nil)
        #expect(store.openContextSwitchOffer == nil)

        // The composer clears optimistically on Switch. Even an accept-time failure (the kill
        // switch moved here) must retain that exact draft until dismissal restores it.
        await store.contextSwitchDraftChanged(draft, verdict: draftVerdict, for: sessionID)
        let failingOffer = try #require(store.contextSwitchOffer(for: sessionID))
        store.contextSwitchEnabled = false
        await store.acceptContextSwitch(
            failingOffer.id, for: sessionID, pendingDraft: draft)
        guard case .failed = store.contextSwitchOffer(for: sessionID)?.phase else {
            Issue.record("accept-time failure did not leave a failed card")
            return
        }
        #expect(store.contextSwitchStashedDraft(for: sessionID) == draft)
        #expect(await store.cancelContextSwitchPreparation(
            failingOffer.id, for: sessionID) == draft)
    }

    @Test(.timeLimit(.minutes(1)))
    func acceptingOfferHidesTheBriefAndSendsItWithTheStashedDraft() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = repo.root
        let transcripts = URL(fileURLWithPath: repo.container)
            .appendingPathComponent("transcripts-accept")
        let oldTurns = LockedBox(0)
        let oldBackend = ScriptedBackend { emitter, _ in
            let turn = oldTurns.get() + 1
            oldTurns.set(turn)
            emitter.emit(.sessionStarted(SessionStarted(
                backendSessionID: "old-native", model: "gpt-6.1-sol", cwd: root,
                toolNames: [])))
            let reply = turn == 1
                ? "The API endpoint is complete."
                : "# Handover\n\nThe API is complete. Build the settings UI next."
            emitter.emit(.assistantText(TextChunk(
                messageID: "old-\(turn)", text: reply, isPartial: false)))
            emitter.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            emitter.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let newBackend = ScriptedBackend { emitter, _ in
            emitter.emit(.sessionStarted(SessionStarted(
                backendSessionID: "new-native", model: "claude-opus-5-5", cwd: root,
                toolNames: [])))
            emitter.emit(.assistantText(TextChunk(
                messageID: "new", text: "The settings UI is underway.", isPartial: false)))
            emitter.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            emitter.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(),
            transcriptsDir: transcripts
        ) { session in
            session.backend == .codex ? oldBackend : newBackend
        }
        store.contextSwitchEnabled = true
        store.defaultModel = "claude-opus-5-5"
        store.defaultEffort = "high"

        let project = try #require(await store.addProject(
            name: "context-switch-accept", rootPath: root, defaultBranch: "main"))
        let sessionID = try await store.createSession(
            in: project, title: "backend work", prompt: "Implement the API endpoint",
            model: "gpt-6.1-sol", effort: "xhigh",
            routing: RoutingNote(
                purpose: .backendImpl, level: .deep, reason: "Backend · Deep"),
            useWorktree: false)
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        let draft = "Build the SwiftUI settings screen and toolbar layout"
        await store.contextSwitchDraftChanged(
            draft,
            verdict: PurposeVerdict(
                purpose: .frontendImpl, confidence: .high, source: .heuristic,
                reason: "draft UI signal"),
            for: sessionID)
        let offer = try #require(store.contextSwitchOffer(for: sessionID))
        await store.acceptContextSwitch(offer.id, for: sessionID, pendingDraft: draft)
        await store.awaitOpenSessionSettled()

        #expect(oldBackend.shutdownCount == 1)
        #expect(oldBackend.lastResume?.prompt?.plainText?.contains(
            "Write a complete handover brief") == true)
        let firstNewRun = try #require(newBackend.lastRun)
        #expect(newBackend.lastResume == nil)
        #expect(firstNewRun.model == "claude-opus-5-5")
        #expect(firstNewRun.prompt.plainText?.contains("The API is complete") == true)
        #expect(firstNewRun.prompt.plainText?.contains(draft) == true)
        #expect(store.openSession?.backend == .claudeCode)
        #expect(store.openSession?.routedPurpose == PromptPurpose.frontendImpl.rawValue)
        #expect(store.contextSwitchOffer(for: sessionID) == nil)
        let visibleDrafts = store.openTranscript.compactMap { event -> String? in
            if case .userText(let chunk) = event.kind, chunk.text == draft { return chunk.text }
            return nil
        }
        #expect(visibleDrafts == [draft])
        // The brief rides the prompt only. Neither the machine request for it nor the brief itself
        // may show up in the chat — the transcript reads as if the switch simply happened.
        #expect(store.openTranscript.allSatisfy { event in
            switch event.kind {
            case .userText(let chunk):
                return !chunk.text.contains("Write a complete handover brief")
            case .assistantText(let chunk), .thinking(let chunk):
                return !chunk.text.contains("Build the settings UI next")
            case .runFinished(let finished):
                return finished.finalText?.contains("Build the settings UI next") != true
            default:
                return true
            }
        })
        #expect(store.openTranscript.contains { event in
            if case .note(let note) = event.kind {
                return note.text.contains("your next message carries the handover brief")
            }
            return false
        })
        #expect(await store.liveSnapshot(sessionID)?.session.pendingHandover == nil)
    }

}
