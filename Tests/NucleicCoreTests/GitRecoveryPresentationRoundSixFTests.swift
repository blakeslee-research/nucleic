// H3 round 6f (W6, review RC-11, decision H3-D136): every recovery item has a way out in the list. An interrupted
// operation or a kept stash is acknowledged; a branch a cleanup deleted is restored or released; a record that failed
// the checks is discarded, and one a NEWER build of Nucleic wrote is discarded only behind a warning. The presentation is
// a pure function, so these tests run without a view; the texts are the plan's (M40), plain sentences without git
// internals.
#if DEBUG && !os(Windows)
import Foundation
import Testing

@testable import NucleicCore

@Suite("H3 round 6f (W6): the recovery list offers every action the store supports")
struct GitRecoveryPresentationRoundSixFTests {
    private static let projects = [GitRecoveryProject(name: "App", rootPath: "/Users/me/code/app")]
    private static let repository = "/Users/me/code/app/.git"

    private func item(
        _ id: String, kind: GitRecoveryItem.Kind, summary: String = "The app's own sentence.",
        discardAction: String? = nil, fromNewerBuild: Bool = false
    ) -> GitRecoveryItem {
        var made = GitRecoveryItem(
            id: id, kind: kind, repository: Self.repository, checkoutPath: nil, targetRef: nil, sourceBranch: nil,
            summary: summary, stashOID: nil, recoveryRef: nil, discardAction: discardAction)
        made.fromNewerBuild = fromNewerBuild
        return made
    }

    private func row(_ item: GitRecoveryItem) throws -> GitRecoveryRow {
        try #require(GitRecoveryPresentation.rows(items: [item], projects: Self.projects).first)
    }

    // MARK: every kind has a way out

    /// RC-11's proof. Fails when `rows` builds no action for these kinds (the list then showed a row with no button for
    /// an interrupted operation, a kept stash or a deleted branch): `GitRecoveryPresentation.swift`, `rows`, the `switch
    /// item.kind` removed.
    @Test func everyKindHasAWayOut() throws {
        let needsDecision = try row(item("a", kind: .needsDecision))
        #expect(needsDecision.acknowledgeTitle == "Acknowledge")
        #expect(needsDecision.actions == [.acknowledge(title: "Acknowledge")])

        let stash = try row(item("b", kind: .stashRetained))
        #expect(stash.actions == [.acknowledge(title: "Acknowledge")])

        let branch = try row(item("c", kind: .branchRetained))
        #expect(branch.restoreBranchTitle == "Restore Branch")
        #expect(branch.releaseBranchTitle == "Release")
        #expect(branch.actions == [.restoreBranch(title: "Restore Branch"), .releaseBranch(title: "Release")])
        #expect(branch.acknowledgeTitle == nil)

        // A rejected record keeps its Discard, with no warning.
        let rejected = try row(item(
            "/Users/me/code/app/.git/nucleic-journal/x.json", kind: .journalUnreadable,
            discardAction: HostGitRecoveryTexts.discardAction))
        #expect(rejected.actions == [.discard(title: "Discard")])
        #expect(rejected.discardWarning == nil)

        // Nothing but Discard is ever offered for a plain item, and no row offers an action twice.
        for kind in [GitRecoveryItem.Kind.needsDecision, .stashRetained, .branchRetained] {
            let made = try row(item("k-\(kind.rawValue)", kind: kind))
            #expect(made.discardTitle == nil && made.discardWarning == nil)
            #expect(made.actions.count == Set(made.actions.map { "\($0)" }).count)
        }
    }

    // MARK: a newer build's record

    /// RC-11's second proof. A record marked as a newer build's that carries the Discard action gives a row whose Discard
    /// needs the warning; a plain rejected record's does not. Fails when the row carries no warning for it
    /// (`GitRecoveryPresentation.swift`, `rows`, `if item.fromNewerBuild { warning = … }` removed): the list would then
    /// confirm with the plain message, as for a record that is only damaged.
    @Test func aNewerBuildRecordOffersDiscardWithItsWarning() throws {
        let newer = try row(item(
            "/Users/me/code/app/.git/nucleic-journal/y.json", kind: .journalUnreadable,
            summary: "A Git operation record in this repository was written by a version of Nucleic "
                + GitRecoveryText.newerBuildMarker + " (record format 99).",
            discardAction: HostGitRecoveryTexts.discardAction, fromNewerBuild: true))
        #expect(newer.actions == [.discard(title: "Discard")])
        #expect(newer.discardWarning == GitRecoveryPresentation.newerBuildDiscardWarning)
        #expect(newer.discardWarning != GitRecoveryPresentation.discardConfirmationMessage)
        // The row keeps the app's text that names it as a newer version's, unchanged.
        #expect(newer.text.contains(GitRecoveryText.newerBuildMarker))

        // Marked as a newer build's but with no Discard (it could not be identified): no Discard, no warning to show.
        let unidentified = try row(item("/x/y.json", kind: .journalUnreadable, fromNewerBuild: true))
        #expect(unidentified.actions.isEmpty && unidentified.discardWarning == nil)
    }

    // MARK: the texts (M40)

    /// Plain sentences for a person: no git command, no ref, no path, no raw output in any of them.
    @Test func noTextHoldsGitInternalsOrPaths() {
        let texts = [
            GitRecoveryPresentation.acknowledgeConfirmationTitle, GitRecoveryPresentation.acknowledgeConfirmationMessage,
            GitRecoveryPresentation.releaseConfirmationTitle, GitRecoveryPresentation.releaseConfirmationMessage,
            GitRecoveryPresentation.newerBuildDiscardWarning, GitRecoveryPresentation.actionFailedText,
        ]
        for text in texts {
            #expect(!text.contains("/") && !text.contains("`") && !text.contains("refs/") && !text.contains("git -"))
        }
    }

    // MARK: Discard is now offered for a newer build's record (offerDiscard)

}
#endif
