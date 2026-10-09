import Foundation
import Testing

@testable import NucleicCore
@testable import HydrangeaProtocol

/// The safety argument for auto-detecting worktrees is entirely about *bias*: a spare worktree is
/// disk, a missing one is the user's own checkout being edited with no branch to merge and no way
/// to promote the session afterward. So these tests pin the asymmetry rather than the accuracy —
/// every ambiguous input must land on "worktree", and only an unambiguously read-only chat with no
/// structural veto may skip one.
@Suite("WorktreeNecessity — conservative auto-detection")
struct WorktreeNecessityTests {
    /// A clean read-only ask: no mutation verb anywhere, question-shaped.
    let readOnlyPrompt = "what does WorktreeManager.create do?"

    let confidences: [PurposeVerdict.Confidence] = [.low, .medium, .high]

    /// Every label except `review` — the ones that may write, plus the `general` fallback.
    let mutatingPurposes: [PromptPurpose] = [
        .planning, .backendImpl, .frontendImpl, .quickFix,
        .refactor, .debugging, .writing, .general,
    ]

    func verdict(
        _ purpose: PromptPurpose,
        _ confidence: PurposeVerdict.Confidence
    ) -> PurposeVerdict {
        PurposeVerdict(
            purpose: purpose, confidence: confidence, source: .custom, reason: "test")
    }

    // MARK: - Explicit modes

    @Test("A pinned mode ignores every signal, and says it wasn't automatic")
    func pinsOverrideSignals() {
        let on = WorktreeNecessity.decide(
            mode: .always, verdict: verdict(.review, .high), prompt: readOnlyPrompt)
        #expect(on.useWorktree)
        #expect(on.automatic == false)

        // `never` even overrides the vetoes — the user is allowed to be wrong on purpose.
        let off = WorktreeNecessity.decide(
            mode: .never, verdict: verdict(.backendImpl, .high),
            prompt: "rewrite the whole scheduler", attachmentCount: 3, autoShip: true,
            orchestra: true, mainCheckoutBusy: true)
        #expect(off.useWorktree == false)
        #expect(off.automatic == false)
    }

    // MARK: - The bias

    @Test("Every mutating purpose gets a worktree, at every confidence")
    func mutatingPurposesAlwaysGetWorktree() {
        for purpose in mutatingPurposes {
            for confidence in confidences {
                let decision = WorktreeNecessity.decide(
                    mode: .auto, verdict: verdict(purpose, confidence),
                    prompt: "make the sidebar collapse")
                #expect(decision.useWorktree, "\(purpose)/\(confidence) should get a worktree")
                #expect(decision.automatic)
            }
        }
    }

    @Test("A confident review verdict skips the worktree")
    func confidentReviewSkips() {
        for confidence in confidences where confidence >= .medium {
            let decision = WorktreeNecessity.decide(
                mode: .auto, verdict: verdict(.review, confidence), prompt: readOnlyPrompt)
            #expect(decision.useWorktree == false)
            #expect(decision.automatic)
        }
    }

    @Test("A low-confidence review verdict is not enough on its own")
    func lowConfidenceReviewStillGetsWorktree() {
        // The prompt carries a mutation verb, so the shape read can't rescue it either — which is
        // the point: a shaky verdict must not be the only thing standing between the classifier
        // and the user's checkout.
        let decision = WorktreeNecessity.decide(
            mode: .auto, verdict: verdict(.review, .low),
            prompt: "look at the router and fix the fallback")
        #expect(decision.useWorktree)
    }

    @Test("No verdict at all falls back to the prompt's shape")
    func missingVerdictUsesShape() {
        #expect(
            WorktreeNecessity.decide(mode: .auto, verdict: nil, prompt: readOnlyPrompt)
                .useWorktree == false)
        #expect(
            WorktreeNecessity.decide(mode: .auto, verdict: nil, prompt: "add a retry there")
                .useWorktree)
    }

    // MARK: - Structural vetoes

    @Test("Each veto forces a worktree even on a perfect read-only prompt")
    func vetoesOverrideReadOnlySignal() {
        let confident = verdict(.review, .high)
        let cases: [(String, WorktreeDecision)] = [
            ("attachments", WorktreeNecessity.decide(
                mode: .auto, verdict: confident, prompt: readOnlyPrompt, attachmentCount: 1)),
            ("autoship", WorktreeNecessity.decide(
                mode: .auto, verdict: confident, prompt: readOnlyPrompt, autoShip: true)),
            ("orchestra", WorktreeNecessity.decide(
                mode: .auto, verdict: confident, prompt: readOnlyPrompt, orchestra: true)),
            ("busy main checkout", WorktreeNecessity.decide(
                mode: .auto, verdict: confident, prompt: readOnlyPrompt, mainCheckoutBusy: true)),
        ]
        for (name, decision) in cases {
            #expect(decision.useWorktree, "\(name) should veto skipping the worktree")
            #expect(decision.automatic)
        }
    }

    // MARK: - Prompt shape

    @Test("A mutation verb anywhere vetoes the read-only shape")
    func mutationVerbVetoesShape() {
        // Reads as a question for all but its last two words — the exact case the conjunction rule
        // exists for.
        #expect(ReadOnlyPromptShape.isReadOnly("explain why the build fails and fix it") == false)
        #expect(ReadOnlyPromptShape.isReadOnly("what's in this file? get rid of the dead code")
            == false)
        #expect(ReadOnlyPromptShape.isReadOnly("where is the retry logic, and can you clean it up?")
            == false)
    }

    @Test("Plain questions and read verbs read as read-only")
    func readOnlyShapes() {
        for prompt in [
            "what does WorktreeManager.create do?",
            "explain how the session lock works",
            "audit the intelligence router for dead rows",
            "GitWorktreeManager.prune?",
            "where is the autoship reconciliation",
        ] {
            #expect(ReadOnlyPromptShape.isReadOnly(prompt), "\(prompt) should read as read-only")
        }
    }

    @Test("A symbol spelled with a mutation verb doesn't read as an instruction")
    func codeReferencesDontVeto() {
        // The name of a method is not an ask to perform it — without this the veto fires on most
        // questions about the codebase, since so many symbols are `create`/`update`/`remove`.
        for prompt in [
            "explain SessionController.updateStatus",
            "what does `store.removeProject` do?",
            "describe how GitWorktreeManager.create is called",
            "where is Sources/NucleicCore/AppStore.swift's session lock released",
        ] {
            #expect(ReadOnlyPromptShape.isReadOnly(prompt), "\(prompt) should read as read-only")
        }
        // Stripping only applies to code-shaped tokens; the plain verb still vetoes.
        #expect(ReadOnlyPromptShape.isReadOnly("explain the router and update the docs") == false)
    }

    @Test("An empty or shapeless prompt is never read-only")
    func shapelessPromptsAreNotReadOnly() {
        #expect(ReadOnlyPromptShape.isReadOnly("") == false)
        #expect(ReadOnlyPromptShape.isReadOnly("   \n ") == false)
        // No read verb, no question mark — a bare noun phrase could be anything.
        #expect(ReadOnlyPromptShape.isReadOnly("the sidebar animation") == false)
    }
}
