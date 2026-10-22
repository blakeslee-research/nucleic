import Foundation
import Testing

@testable import NucleicCore

private struct FixedPurposeModel: PurposeModelClassifying {
    var verdict: PurposeVerdict?
    func classify(prompt: String) async -> PurposeVerdict? { verdict }
}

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

private final class ReplyCloud: CloudPurposeClassifying, @unchecked Sendable {
    let model = CloudPurposeModel.haiku
    let verdict: PurposeVerdict?
    let calls = LockedBox(0)

    init(verdict: PurposeVerdict?) { self.verdict = verdict }

    func classify(prompt: String) async -> PurposeVerdict? { verdict }

    func classifyReply(prose: String) async -> PurposeVerdict? {
        calls.set(calls.get() + 1)
        return verdict
    }
}

private actor ContextSwitchHandoverGate {
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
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

    /// The chat already runs the model the Codex lane resolves Frontend · Deep to, so the offer
    /// would be a switch to where the session already is. Astra, not Sol: the frontend row keeps
    /// Claude ahead by design, and below it Astra outranks Sol at this stop.
    @Test func sameModelAndQuotaBlockedRoutesAreSuppressed() {
        let chat = session(model: "gpt-6-astra")
        let codexOnly = routing(
            connected: [.codex], fallbackModel: "gpt-6.1-sol", fallbackEffort: "xhigh")
        #expect(evaluate(chat, routing: codexOnly) == .ineligible(.target(.sameModel)))

        let claudeBlocked = routing(
            connected: [.claudeCode],
            limits: IntelligenceRouter.Limits(providers: [.claudeCode]))
        guard case .ineligible(.target(.unavailable(let reason))) =
            evaluate(chat, routing: claudeBlocked)
        else {
            Issue.record("expected a quota-blocked target")
            return
        }
        #expect(reason.contains("usage limit"))
    }

    @Test func fallbackEffortIsClampedAndUnknownFallbackBackendsAreRejected() throws {
        let chat = session(model: "claude-opus-5-5")
        let fallback = routing(
            connected: [], fallbackModel: "gpt-5.5-codex", fallbackEffort: "max")
        let offer = try #require(offered(evaluate(chat, routing: fallback)))
        #expect(offer.resolution.model == "gpt-5.5-codex")
        #expect(offer.resolution.effort == "xhigh")
        #expect(offer.targetBackend == .codex)

        let unknown = routing(
            connected: [], fallbackModel: "mystery-model", fallbackEffort: "high")
        #expect(evaluate(chat, routing: unknown)
            == .ineligible(.target(.unknownBackend(model: "mystery-model"))))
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

    @Test func fullDeclineExpiresOnlyAfterBothThresholds() throws {
        let offer = try #require(offered(evaluate(session())))
        var throttle = ContextSwitchThrottle()
        throttle.decline(offer, atUserTurn: 5, now: now)

        #expect(throttle.isSuppressed(
            offer, atUserTurn: 14, now: now.addingTimeInterval(21 * 60)))
        #expect(throttle.isSuppressed(
            offer, atUserTurn: 15, now: now.addingTimeInterval(19 * 60)))
        #expect(!throttle.isSuppressed(
            offer, atUserTurn: 15, now: now.addingTimeInterval(20 * 60)))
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

    @Test func implicitDeclineUsesShortTurnOnlyCooldown() throws {
        let offer = try #require(offered(evaluate(session())))
        var throttle = ContextSwitchThrottle()
        throttle.implicitlyDecline(offer, atUserTurn: 20)

        #expect(throttle.isSuppressed(
            offer, atUserTurn: 21, now: now.addingTimeInterval(24 * 60 * 60)))
        #expect(!throttle.isSuppressed(
            offer, atUserTurn: 22, now: now.addingTimeInterval(1)))
    }

    @Test func acceptClearsOnlyThatSessionsCooldownsAndRebaselineStopsTheOldOffer() throws {
        var firstSession = session()
        let firstOffer = try #require(offered(evaluate(firstSession)))
        let secondSession = session()
        let secondOffer = try #require(offered(evaluate(secondSession)))
        var throttle = ContextSwitchThrottle()
        throttle.decline(firstOffer, atUserTurn: 1, now: now)
        throttle.decline(secondOffer, atUserTurn: 1, now: now)

        throttle.accept(firstOffer)
        #expect(!throttle.isSuppressed(firstOffer, atUserTurn: 1, now: now))
        #expect(throttle.isSuppressed(secondOffer, atUserTurn: 1, now: now))

        firstSession.routedPurpose = PromptPurpose.frontendImpl.rawValue
        firstSession.routedReason = "context-switched from backendImpl: frontend"
        #expect(evaluate(firstSession, throttle: throttle)
            == .ineligible(.target(.samePurpose)))
    }

    @Test func offerIdentityChangesOnlyWithPurposeOrResolvedModel() throws {
        let chat = session()
        let original = try #require(offered(evaluate(chat)))
        let repeated = try #require(offered(evaluate(
            chat,
            verdict: PurposeVerdict(
                purpose: .frontendImpl, confidence: .high, source: .custom,
                reason: "different classifier source"))))
        #expect(original.identity == repeated.identity)

        let changed = try #require(offered(evaluate(
            chat, verdict: verdict(.writing),
            routing: routing(
                connected: [.grok], fallbackModel: "grok-4.7",
                fallbackEffort: "high"))))
        #expect(original.identity != changed.identity)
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

    @Test func replyProseStripsFencedCodeAndKeepsTailLanguage() throws {
        let reply = """
            The service migration is complete.

            ```swift
            struct SettingsView: View {
                var body: some View { Button("UI toolbar layout") {} }
            }
            ```

            Next I will update the API endpoint schema and server cache.
            """
        let prose = try #require(HeuristicSummary.contextSwitchReplyProse(reply))
        #expect(prose.contains("service migration"))
        #expect(prose.contains("API endpoint schema"))
        #expect(!prose.contains("SettingsView"))
        #expect(!prose.contains("toolbar layout"))
        #expect(HeuristicPurposeClassifier.classify(prose).purpose == .backendImpl)

        let long = String(repeating: "old context words ", count: 100)
            + "Now build the SwiftUI settings view, toolbar, and screen layout."
        let tail = try #require(HeuristicSummary.contextSwitchReplyProse(
            long, characterLimit: 100))
        #expect(tail.contains("SwiftUI settings view"))
        #expect(tail.count <= 100)

        let unclosed = "Summary prose.\n```swift\nButton(\"UI view layout\")"
        #expect(HeuristicSummary.contextSwitchReplyProse(unclosed) == "Summary prose.")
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

    @Test func turnTextIgnoresToolPayloadsAndMarksReplyQuestions() throws {
        let sid = SessionID(rawValue: "context-turn")
        func event(_ seq: UInt64, _ kind: AgentEvent.Kind) -> AgentEvent {
            AgentEvent(
                sessionID: sid, seq: seq, at: now, backend: .codex,
                nativeType: nil, kind: kind)
        }
        let events = [
            event(1, .userText(TextChunk(
                messageID: "u", text: "Finish the API endpoint and database schema",
                isPartial: false))),
            event(2, .toolResult(ToolResult(
                toolCallID: "t", content: .string(
                    "SwiftUI SettingsView Button toolbar screen layout animation"),
                isError: false))),
            event(3, .assistantText(TextChunk(
                messageID: "a", text: "The backend is done. Should I update the UI next?",
                isPartial: false))),
        ]
        let text = try #require(HeuristicSummary.contextSwitchTurnText(events))
        #expect(text.request.contains("database schema"))
        #expect(text.replyProse == "The backend is done. Should I update the UI next?")
        #expect(text.replyEndsInQuestion)
        #expect(text.replyProse?.contains("SettingsView") == false)
    }

    @Test func promptLaneUsesOnlyHeuristicAndBundledModel() async {
        let modelVerdict = PurposeVerdict(
            purpose: .frontendImpl, confidence: .high, source: .custom,
            reason: "bundled model")
        let result = await ContextSwitchPurposeClassifier.classify(
            "Please handle this substantial but deliberately keyword-neutral request",
            modelClassifier: FixedPurposeModel(verdict: modelVerdict))
        #expect(result == modelVerdict)

        let heuristic = await ContextSwitchPurposeClassifier.classify(
            "Build the API endpoint and database schema",
            modelClassifier: FixedPurposeModel(verdict: verdict(.writing)))
        #expect(heuristic.purpose == .backendImpl)
        #expect(heuristic.source == .heuristic)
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

    @Test func confidentAFMReplyVerdictKeepsTheProseOffTheNetwork() async {
        let intelligence = ReplyIntelligence(verdict: afm(.frontendImpl, .high))
        let cloud = ReplyCloud(verdict: cloudVerdict(.debugging))
        let result = await ContextSwitchReplyClassifier.classify(
            Self.driftingReply, intelligence: intelligence, cloud: cloud)
        #expect(result?.purpose == .frontendImpl)
        #expect(result?.source == .afm)
        #expect(intelligence.calls.get() == 1)
        // Not merely out-voted — never asked. Opting into a cloud classifier must not mean every
        // settled turn's reply prose is uploaded.
        #expect(cloud.calls.get() == 0)
    }

    @Test func unsureAFMHandsTheReplyToTheOptInCloudLane() async {
        let intelligence = ReplyIntelligence(verdict: afm(.debugging, .low))
        let cloud = ReplyCloud(verdict: cloudVerdict(.frontendImpl))
        let result = await ContextSwitchReplyClassifier.classify(
            Self.driftingReply, intelligence: intelligence, cloud: cloud)
        #expect(result?.purpose == .frontendImpl)
        #expect(result?.source == .cloud)
        #expect(intelligence.calls.get() == 1)
        #expect(cloud.calls.get() == 1)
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

    /// Apple Intelligence off and no cloud classifier chosen: the reply contributes nothing, and
    /// Context Switch falls back to the prompt exactly as it does for a reply-less turn.
    @Test func replyLaneIsSilentWhenNeitherModelIsAvailable() async {
        let result = await ContextSwitchReplyClassifier.classify(
            Self.driftingReply, intelligence: nil, cloud: nil)
        #expect(result == nil)
        #expect(
            ContextSwitchTurnVerdict.select(
                prompt: verdict(.backendImpl), reply: result,
                routedPurpose: .backendImpl, replyEndsInQuestion: false) == nil)
    }

    @Test func shortRepliesSpendNoModelCallAtAll() async {
        let intelligence = ReplyIntelligence(verdict: afm(.frontendImpl, .high))
        let cloud = ReplyCloud(verdict: cloudVerdict(.frontendImpl))
        let result = await ContextSwitchReplyClassifier.classify(
            "Done — tests pass.", intelligence: intelligence, cloud: cloud)
        #expect(result == nil)
        #expect(intelligence.calls.get() == 0)
        #expect(cloud.calls.get() == 0)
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
    func disabledCanaryLogsWouldHaveOfferedWithoutPublishingACard() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = repo.root
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(),
            transcriptsDir: URL(fileURLWithPath: repo.container)
                .appendingPathComponent("transcripts-canary")
        ) { _ in
            ScriptedBackend { emitter, _ in
                emitter.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "canary-source", model: "gpt-6.1-sol",
                    cwd: root, toolNames: [])))
                emitter.emit(.assistantText(TextChunk(
                    messageID: "reply",
                    text: "The API is complete. Next I will build the SwiftUI settings screen, "
                        + "toolbar, and view layout.",
                    isPartial: false)))
                emitter.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        store.contextSwitchEnabled = false
        store.defaultModel = "claude-opus-5-5"
        store.defaultEffort = "high"
        store.intelligence = KeywordReplyIntelligence()  // stands in for the AFM reply lane
        // Identities, not counts: the log is seeded from disk and trimmed to its newest 50, so on a
        // machine that has run this before the length saturates and a count check goes vacuous.
        let initialCanaryIDs = Set(store.contextSwitchCanaryEvents.map(\.id))

        let project = try #require(await store.addProject(
            name: "context-switch-canary", rootPath: root, defaultBranch: "main"))
        let sessionID = try await store.createSession(
            in: project, title: "backend work",
            prompt: "Finish the API endpoint and database schema",
            model: "gpt-6.1-sol", effort: "xhigh",
            routing: RoutingNote(
                purpose: .backendImpl, level: .deep, reason: "Backend · Deep"),
            useWorktree: false)
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        #expect(store.contextSwitchOffer(for: sessionID) == nil)
        let turnEvents = store.contextSwitchCanaryEvents.filter { !initialCanaryIDs.contains($0.id) }
        #expect(turnEvents.count == 1)
        let turnEvent = try #require(turnEvents.last)
        #expect(turnEvent.trigger == .turnEnd)
        #expect(turnEvent.fromPurpose == PromptPurpose.backendImpl.rawValue)
        #expect(turnEvent.toPurpose == PromptPurpose.frontendImpl.rawValue)
        #expect(turnEvent.model == "claude-opus-5-5")
        #expect(turnEvent.confidence == PurposeVerdict.Confidence.high.rawValue)

        // Draft edits with the same offer identity are one canary situation, not one log line per
        // debounce. Disabled remains classifier-eligible while still publishing no card.
        #expect(await store.contextSwitchDraftIsEligible(sessionID))
        let settledIDs = Set(store.contextSwitchCanaryEvents.map(\.id))
        let draft = "Build the SwiftUI settings screen, toolbar, and responsive view layout"
        let verdict = PurposeVerdict(
            purpose: .frontendImpl, confidence: .high, source: .heuristic,
            reason: "draft UI signal")
        await store.contextSwitchDraftChanged(draft, verdict: verdict, for: sessionID)
        await store.contextSwitchDraftChanged(draft + " now", verdict: verdict, for: sessionID)
        #expect(store.contextSwitchOffer(for: sessionID) == nil)
        let draftEvents = store.contextSwitchCanaryEvents.filter { !settledIDs.contains($0.id) }
        #expect(draftEvents.count == 1)
        #expect(draftEvents.last?.trigger == .draft)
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

    @Test(.timeLimit(.minutes(1)))
    func acceptingWithNoDraftStartsNothingAndHoldsTheBriefForTheNextMessage() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = repo.root
        let oldTurns = LockedBox(0)
        let oldBackend = ScriptedBackend { emitter, _ in
            let turn = oldTurns.get() + 1
            oldTurns.set(turn)
            emitter.emit(.sessionStarted(SessionStarted(
                backendSessionID: "old-native", model: "gpt-6.1-sol", cwd: root,
                toolNames: [])))
            let reply = turn == 1
                ? "The API endpoint is complete. Next I will build the SwiftUI settings "
                    + "screen, toolbar, and view layout."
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
        let database = try GRDBMetadataStore(path: nil)
        let store = AppStore(
            database: database,
            worktrees: GitWorktreeManager(),
            transcriptsDir: URL(fileURLWithPath: repo.container)
                .appendingPathComponent("transcripts-no-draft")
        ) { session in
            session.backend == .codex ? oldBackend : newBackend
        }
        store.contextSwitchEnabled = true
        store.defaultModel = "claude-opus-5-5"
        store.defaultEffort = "high"
        store.intelligence = KeywordReplyIntelligence()

        let project = try #require(await store.addProject(
            name: "context-switch-no-draft", rootPath: root, defaultBranch: "main"))
        let sessionID = try await store.createSession(
            in: project, title: "backend work",
            prompt: "Finish the API endpoint and database schema",
            model: "gpt-6.1-sol", effort: "xhigh",
            routing: RoutingNote(
                purpose: .backendImpl, level: .deep, reason: "Backend · Deep"),
            useWorktree: false)
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        // A turn-end offer carries no draft, so accepting it must start nothing at all.
        let offer = try #require(store.contextSwitchOffer(for: sessionID))
        guard case .turnEnd = offer.trigger else {
            Issue.record("expected a turn-end offer with no draft attached")
            return
        }
        await store.acceptContextSwitch(offer.id, for: sessionID, pendingDraft: nil)
        await store.awaitOpenSessionSettled()

        #expect(newBackend.lastRun == nil)
        #expect(newBackend.lastResume == nil)
        #expect(store.openSession?.backend == .claudeCode)
        #expect(store.openSession?.status == .awaitingInput)
        let held = try #require(await store.liveSnapshot(sessionID)?.session.pendingHandover)
        #expect(held.contains("Build the settings UI next"))
        // Durable: quitting between the switch and the next message must not lose the context.
        #expect(try await database.loadSession(id: sessionID)?.pendingHandover == held)

        // The next ordinary message is the one that carries it.
        await store.sendToOpenSession("Build the settings screen")
        await store.awaitOpenSessionSettled()
        let run = try #require(newBackend.lastRun)
        #expect(run.prompt.plainText?.contains("--- HANDOVER BRIEF ---") == true)
        #expect(run.prompt.plainText?.contains("Build the settings UI next") == true)
        #expect(run.prompt.plainText?.contains(
            "The user's next request:\nBuild the settings screen") == true)
        #expect(await store.liveSnapshot(sessionID)?.session.pendingHandover == nil)
        #expect(try await database.loadSession(id: sessionID)?.pendingHandover == nil)
        let visibleUserText = store.openTranscript.compactMap { event -> String? in
            if case .userText(let chunk) = event.kind { return chunk.text }
            return nil
        }
        #expect(visibleUserText.contains("Build the settings screen"))
        #expect(!visibleUserText.contains { $0.contains("HANDOVER BRIEF") })
    }

    @Test(.timeLimit(.minutes(1)))
    func preparingHandoverStashesSendsOutsideOldControllerAndCancelRestoresThem() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = repo.root
        let gate = ContextSwitchHandoverGate()
        let oldTurns = LockedBox(0)
        let oldBackend = ScriptedBackend { emitter, _ in
            let turn = oldTurns.get() + 1
            oldTurns.set(turn)
            emitter.emit(.sessionStarted(SessionStarted(
                backendSessionID: "old-native", model: "gpt-6.1-sol", cwd: root,
                toolNames: [])))
            if turn == 1 {
                emitter.emit(.assistantText(TextChunk(
                    messageID: "old", text: "API complete.", isPartial: false)))
            } else {
                await gate.wait()
                emitter.emit(.assistantText(TextChunk(
                    messageID: "brief", text: "Handover brief.", isPartial: false)))
            }
            emitter.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let unusedNewBackend = ScriptedBackend { _, _ in }
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(),
            transcriptsDir: URL(fileURLWithPath: repo.container)
                .appendingPathComponent("transcripts-cancel")
        ) { session in
            session.backend == .codex ? oldBackend : unusedNewBackend
        }
        store.contextSwitchEnabled = true
        store.defaultModel = "claude-opus-5-5"
        store.defaultEffort = "high"

        let project = try #require(await store.addProject(
            name: "context-switch-cancel", rootPath: root, defaultBranch: "main"))
        let sessionID = try await store.createSession(
            in: project, title: "backend work", prompt: "Implement the API endpoint",
            model: "gpt-6.1-sol", effort: "xhigh",
            routing: RoutingNote(
                purpose: .backendImpl, level: .deep, reason: "Backend · Deep"),
            useWorktree: false)
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()
        let initialDraft = "Build the SwiftUI settings screen and toolbar"
        await store.contextSwitchDraftChanged(
            initialDraft,
            verdict: PurposeVerdict(
                purpose: .frontendImpl, confidence: .high, source: .heuristic,
                reason: "draft UI signal"),
            for: sessionID)
        let offer = try #require(store.contextSwitchOffer(for: sessionID))

        let accepting = Task {
            await store.acceptContextSwitch(
                offer.id, for: sessionID, pendingDraft: initialDraft)
        }
        while store.contextSwitchOffer(for: sessionID)?.phase != .preparing {
            await Task.yield()
        }
        let followUp = "Also include keyboard shortcuts"
        await store.sendToOpenSession(followUp)
        #expect(store.contextSwitchStashedDraft(for: sessionID)
            == initialDraft + "\n" + followUp)
        #expect(await store.liveSnapshot(sessionID)?.session.queuedMessages.isEmpty == true)

        let restored = await store.cancelContextSwitchPreparation(
            offer.id, for: sessionID)
        await gate.release()
        await accepting.value
        #expect(restored == initialDraft + "\n" + followUp)
        #expect(store.contextSwitchOffer(for: sessionID) == nil)
        #expect(unusedNewBackend.lastRun == nil)
        #expect(oldBackend.lastResume?.prompt?.plainText?.contains(followUp) == false)
    }
}
