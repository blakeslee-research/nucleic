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

    func verdict(
        _ purpose: PromptPurpose,
        _ confidence: PurposeVerdict.Confidence
    ) -> PurposeVerdict {
        PurposeVerdict(
            purpose: purpose, confidence: confidence, source: .custom, reason: "test")
    }

    // MARK: - Explicit modes

    // MARK: - The bias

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

}
