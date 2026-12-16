#if DEBUG && !os(Windows)
import Foundation
import Testing

@_spi(HostSafety) @testable import HydrangeaHostSafety
@testable import NucleicCore

// Host-git confinement, round SB1, writer SB1-A: the texts (M117 and the interim M118), the two refusals and the two notice
// kinds. Pure: no file, no process. M118's wording is INTERIM (round SB2 owns the final one; limit 196).

@Suite("host-git confinement: the texts of M117 and M118", .serialized)
struct HostGitConfinementTextTests {
    private let subject = "\u{201C}Orchard\u{201D}"

    private func assertPlain(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(!text.contains("`"), "a command or code span in a banner", sourceLocation: sourceLocation)
        #expect(!text.contains("Terminal"), sourceLocation: sourceLocation)
        #expect(!text.contains("terminal"), sourceLocation: sourceLocation)
        #expect(!text.contains("/"), "a path in a banner", sourceLocation: sourceLocation)
        #expect(!text.contains("\n"), sourceLocation: sourceLocation)
        #expect(!text.contains("git "  + "status"), sourceLocation: sourceLocation)
    }

    /// M117: every reason has its own, non-empty text that names the project, says the call was not run, never offers a
    /// retry without the protection (B-3), and holds no command, terminal or path. Fails with a reason falling to a
    /// shared default (two reasons answering the same text) or a text without the project's name.
    @Test(.timeLimit(.minutes(2))) func everyUnavailableReasonHasItsOwnTextThatNamesTheProject() {
        var seen: [String: HostGitConfinementUnavailable] = [:]
        for reason in HostGitConfinementUnavailable.allCases {
            let text = HostGitNoticeTexts.confinementUnavailableText(reason, subject: subject)
            #expect(text.hasPrefix("Nucleic didn't run git in \(subject)."), "\(reason)")
            #expect(text.contains("won't let git write there"), "\(reason)")
            #expect(text.hasSuffix("Change counts keep updating."), "\(reason)")
            #expect(!text.contains("without the protection"), "\(reason)")
            assertPlain(text)
            if let other = seen[text] { Issue.record("\(reason) and \(other) say the same text") }
            seen[text] = reason
        }
        #expect(seen.count == HostGitConfinementUnavailable.allCases.count)
    }

    /// M117's variants: the self-test one says restarting runs the check again, the case-sensitive one says moving the
    /// project helps, the too-many-folders one gives no false way out. Fails with the way-out sentences swapped.
    @Test(.timeLimit(.minutes(2))) func theVariantsGiveTheirOwnWayOut() {
        let selfTest = HostGitNoticeTexts.confinementUnavailableText(.selfTestFailed, subject: subject)
        #expect(selfTest.contains("isn't working on this Mac right now"))
        #expect(selfTest.contains("Restarting Nucleic runs the check again."))
        let caseSensitive = HostGitNoticeTexts.confinementUnavailableText(.caseSensitiveVolume, subject: subject)
        #expect(caseSensitive.contains("upper- and lower-case letters"))
        #expect(caseSensitive.contains("Moving the project to your Mac's own disk"))
        let many = HostGitNoticeTexts.confinementUnavailableText(.tooManyRoots, subject: subject)
        #expect(many.contains("more folders than the protection can hold"))
        #expect(!many.contains("Restarting"))
        #expect(!many.contains("Moving the project"))
    }

    /// M118 without markers: the sentence says git was stopped from writing outside the project, that nothing outside
    /// changed, that the repository is stopped until Nucleic restarts, and names no half-done operation. Fails with the
    /// restart sentence dropped.
    @Test(.timeLimit(.minutes(2))) func theRefusalTextWithoutMarkers() {
        let text = HostGitNoticeTexts.confinedRefusalText(
            markers: [], subject: subject, folder: nil, repositoryHash: "00000000")
        #expect(text.contains("stopped git from writing outside \(subject)"))
        #expect(text.contains("Nothing outside the project was changed"))
        #expect(text.contains("until you restart Nucleic"))
        #expect(!text.contains("half done"))
        #expect(text.contains("may already be in the project's folder"))
        assertPlain(text)
    }

    /// M118 with markers: one sentence names each operation git left half done, once, in the folder's shown name. Fails
    /// with the markers ignored.
    @Test(.timeLimit(.minutes(2))) func theRefusalTextNamesTheHalfDoneOperations() {
        let one = HostGitNoticeTexts.confinedRefusalText(
            markers: [.mergeHead], subject: subject, folder: "/p/chats/Alpha", repositoryHash: "00000000")
        #expect(one.contains("Git stopped part-way through a merge"))
        #expect(one.contains("\u{201C}Alpha\u{201D} may hold it half done"))
        let two = HostGitNoticeTexts.confinedRefusalText(
            markers: [.rebaseMerge, .rebaseApply, .cherryPickHead], subject: subject, folder: "/p/chats/Alpha",
            repositoryHash: "00000000")
        #expect(two.contains("a rebase and a cherry-pick"), "\(two)")
        #expect(two.components(separatedBy: "rebase").count == 2, "a rebase named once: \(two)")
        for marker in HostGitHalfDoneState.Marker.allCases {
            let text = HostGitNoticeTexts.confinedRefusalText(
                markers: [marker], subject: subject, folder: nil, repositoryHash: "00000000")
            #expect(text.contains("half done"), "\(marker)")
            #expect(text.contains("the project may hold it half done"), "\(marker)")
        }
    }

    /// A project or folder name an agent chose is escaped and bounded exactly as the existing texts bound them: a name with
    /// a curly quote, a line break and 300 characters cannot close the quotation, break the line or grow the banner. The
    /// subject is the caller's (already shown); the folder is shown through `HostGitRefusal.folderName`. Fails with the
    /// folder written raw.
    @Test(.timeLimit(.minutes(2))) func namesAreEscapedAndBounded() {
        let hostile = "/p/\u{201C}x\u{201D}\nline " + String(repeating: "n", count: 300)
        let text = HostGitNoticeTexts.confinedRefusalText(
            markers: [.revertHead], subject: subject, folder: hostile, repositoryHash: "00000000")
        #expect(!text.contains("\n"))
        #expect(text.count < 900, "unbounded: \(text.count)")
        let opening = text.filter { $0 == "\u{201C}" }.count
        let closing = text.filter { $0 == "\u{201D}" }.count
        #expect(opening == closing, "a name closed the quotation: \(text)")
        assertPlain(text)
    }

    /// The refusals' own descriptions are the same texts, in the "this repository" subject, and they say what the caller
    /// needs: the first proves nothing was written, the second does not (git may have changed the project before it was
    /// stopped). Fails with `provesNothingWasWritten` true for M118.
    @Test(.timeLimit(.minutes(2))) func theRefusalsDescribeThemselvesWithTheSameTexts() throws {
        let unavailable = HostGitRefusal.confinementUnavailable(.selfTestFailed, repositoryHash: "00000000")
        #expect(
            unavailable.description
                == HostGitNoticeTexts.confinementUnavailableText(.selfTestFailed, subject: "this repository"))
        #expect(unavailable.provesNothingWasWritten)
        #expect(unavailable.errorDescription == unavailable.description)
        let stopped = HostGitRefusal.confinedWriteStoppedOutside(
            repositoryHash: "00000000", halfDone: try halfDone([.mergeHead]))
        #expect(stopped.description.contains("this repository"))
        #expect(stopped.description.contains("Git stopped part-way through a merge"))
        #expect(!stopped.provesNothingWasWritten)
        #expect(unavailable != stopped)
    }

    /// The banner reads the kinds' texts through `HostGitNoticeTexts.text`, the way every other kind does: M117 for a known
    /// detail, the generic "not working" reason for a code this build does not know, M118 for the refusal; both kinds
    /// repeat as the owner asked (M117 once per repository and app run, M118 every interval), with the text independent of
    /// the verb. Fails with a kind missing from the switch (the build breaks) or `repetition` answering `everyInterval`
    /// for M117.
    @Test(.timeLimit(.minutes(2))) func theBannerTextsComeFromTheNoticeKinds() {
        let known = HostGitNotice(
            kind: .confinementUnavailable, commonDirectory: "/p/.git", workTree: "/p", redactedKeys: [], verb: "commit",
            detail: HostGitConfinementUnavailable.caseSensitiveVolume.rawValue)
        #expect(
            HostGitNoticeTexts.text(known, subject: subject, ownTools: "")
                == HostGitNoticeTexts.confinementUnavailableText(.caseSensitiveVolume, subject: subject))
        let unknown = HostGitNotice(
            kind: .confinementUnavailable, commonDirectory: "/p/.git", workTree: nil, redactedKeys: [], verb: "commit",
            detail: "from-a-newer-build")
        #expect(
            HostGitNoticeTexts.text(unknown, subject: subject, ownTools: "")
                == HostGitNoticeTexts.confinementUnavailableText(.selfTestFailed, subject: subject))
        let refused = HostGitNotice(
            kind: .confinedRefusal, commonDirectory: "/p/.git", workTree: "/p", redactedKeys: [], verb: "commit", detail: nil)
        #expect(HostGitNoticeTexts.text(refused, subject: subject, ownTools: "")?.contains("stopped git from writing") == true)
        #expect(HostGitNotice.Kind.confinementUnavailable.repetition == .oncePerRepository)
        #expect(HostGitNotice.Kind.confinedRefusal.repetition == .everyInterval)
        #expect(HostGitNotice.Kind.confinementUnavailable.textVerb("push") == "-")
        #expect(HostGitNotice.Kind.confinedRefusal.textVerb("push") == "-")
        #expect(!HostGitNotice.Kind.confinementUnavailable.isLowPriority)
    }

    /// M117 is told once per repository and app run (the owner's B-2: one banner row): two posts of the same reason
    /// collapse into one notice, a different reason in the same repository is a second one. Fails with `repetition`
    /// answering `everyInterval` for the kind.
    @Test(.timeLimit(.minutes(2))) func theUnavailableBannerIsPostedOncePerRepository() {
        let capture = HostGitLogCapture()
        HostGitNotices.$testCapture.withValue(capture) {
            for _ in 0..<2 {
                HostGitNotices.post(HostGitNotice(
                    kind: .confinementUnavailable, commonDirectory: "/p/.git", workTree: nil, redactedKeys: [],
                    verb: "commit", detail: "self-test-failed"))
            }
            HostGitNotices.post(HostGitNotice(
                kind: .confinementUnavailable, commonDirectory: "/p/.git", workTree: nil, redactedKeys: [],
                verb: "commit", detail: "case-sensitive"))
        }
        #expect(capture.notices.count == 2)
        #expect(capture.notices.map(\.detail) == ["self-test-failed", "case-sensitive"])
    }

    /// The kinds are counted (22 before round SB1, 24 with M117 and M118), each new refusal has its message and its notice
    /// kind, and the refusals' texts are the notices' texts for the same subject. Fails with a kind removed or added
    /// without this count (the owner's approved surface of notices changes visibly).
    @Test(.timeLimit(.minutes(2))) func theNewRefusalsAndKindsAreCounted() throws {
        #expect(HostGitNotice.Kind.allCases.count == 24)
        #expect(HostGitNotice.Kind.allCases.contains(.confinementUnavailable))
        #expect(HostGitNotice.Kind.allCases.contains(.confinedRefusal))
        let refusals: [(HostGitRefusal, HostGitNotice.Kind)] = [
            (.confinementUnavailable(.tooManyPaths, repositoryHash: "00000000"), .confinementUnavailable),
            (.confinedWriteStoppedOutside(repositoryHash: "00000000", halfDone: HostGitHalfDoneState(markers: [])), .confinedRefusal),
        ]
        for (refusal, kind) in refusals {
            #expect(!refusal.description.isEmpty)
            let detail: String? = kind == .confinementUnavailable ? HostGitConfinementUnavailable.tooManyPaths.rawValue : nil
            let notice = HostGitNotice(
                kind: kind, commonDirectory: nil, workTree: nil, redactedKeys: [], verb: "commit", detail: detail)
            #expect(HostGitNoticeTexts.text(notice, subject: "this repository", ownTools: "") == refusal.description)
        }
    }

    // `HostGitHalfDoneState` has no public initialiser; the module's own (internal) one makes it for the tests.
    private func halfDone(_ markers: [HostGitHalfDoneState.Marker]) throws -> HostGitHalfDoneState {
        HostGitHalfDoneState(markers: markers)
    }
}
#endif
