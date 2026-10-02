import Foundation
import Testing

@testable import NucleicApp
@testable import NucleicCore

@Suite("New-chat composer holdover")
@MainActor
struct NewChatComposerHoldoverTests {
    /// A clock the test drives by hand, so expiry is checked without sleeping.
    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_000)
        func advance(_ seconds: TimeInterval) { now += seconds }
    }

    private func makeHoldover(lifetime: TimeInterval = 60) -> (NewChatComposerHoldover, Clock) {
        let clock = Clock()
        return (NewChatComposerHoldover(lifetime: lifetime, now: { clock.now }), clock)
    }

    private func attachment(_ name: String) -> ComposerAttachment {
        ComposerAttachment(filename: name, payload: .data(Data([0x1])), utType: nil)
    }

    @Test func dismissedContentsComeBackWithinTheGracePeriod() {
        let (holdover, clock) = makeHoldover()
        holdover.update(text: "half a thought", attachments: [attachment("shot.png")])
        holdover.beginHold()

        clock.advance(59)
        let resumed = holdover.resume()
        #expect(resumed?.text == "half a thought")
        #expect(resumed?.attachments.map(\.filename) == ["shot.png"])
    }

    @Test func contentsAreDroppedOnceTheGracePeriodLapses() {
        let (holdover, clock) = makeHoldover()
        holdover.update(text: "half a thought", attachments: [])
        holdover.beginHold()

        clock.advance(60)
        #expect(holdover.resume() == nil)
        #expect(!holdover.hasHeldContents)
    }

    /// Resuming hands the contents back to the composer, which owns them again — a second open
    /// without an intervening dismissal must not resurrect them from a stale countdown.
    @Test func resumingStopsTheCountdown() {
        let (holdover, clock) = makeHoldover()
        holdover.update(text: "kept", attachments: [])
        holdover.beginHold()
        _ = holdover.resume()

        clock.advance(600)
        #expect(holdover.hasHeldContents)
        #expect(holdover.resume()?.text == "kept")
    }

    @Test func startingAChatSpendsTheContents() {
        let (holdover, _) = makeHoldover()
        holdover.update(text: "sent already", attachments: [attachment("a.txt")])
        holdover.clear()

        #expect(!holdover.hasHeldContents)
        #expect(holdover.resume() == nil)
    }

    @Test func trustedRoutingSeedSurvivesAnAccidentalDismissal() {
        let (holdover, _) = makeHoldover()
        holdover.update(
            text: "Investigate this report",
            attachments: [attachment("report.json")],
            purposeOverride: .debugging,
            intelligenceLevelOverride: .deep)
        holdover.beginHold()

        let resumed = holdover.resume()
        #expect(resumed?.purposeOverride == .debugging)
        #expect(resumed?.intelligenceLevelOverride == .deep)
    }

    @Test func anEmptyComposerHoldsNothing() {
        let (holdover, _) = makeHoldover()
        holdover.update(text: "   \n ", attachments: [])
        holdover.beginHold()

        #expect(!holdover.hasHeldContents)
        #expect(holdover.resume() == nil)
    }

    /// The §8 reason copy is frozen wording, not a derived fact — pin every spelling here so a
    /// rewording is a deliberate edit to this test, not a silent drift.
    @Test func destinationNoteCopyIsPinned() {
        #expect(NewChatComposer.destinationNoteText(for: .holder(hostName: "Mac mini")) == nil)
        #expect(NewChatComposer.destinationNoteText(for: .unattributed) == nil)
        #expect(
            NewChatComposer.destinationNoteText(for: .materializer(hostName: "Mac mini"))
                == "The first run will materialize this project on Mac mini.")
        #expect(
            NewChatComposer.destinationNoteText(for: .cloner(hostName: "Mac mini"))
                == "Mac mini will clone this repository first.")
        #expect(
            NewChatComposer.destinationNoteText(for: .unavailable(reason: .noDurableProjectState))
                == "This project has no complete Hydrangea snapshot yet.")
        #expect(
            NewChatComposer.destinationNoteText(for: .unavailable(reason: .noDecryptingHost))
                == "No free mesh host can decrypt this project yet.")
        #expect(
            NewChatComposer.destinationNoteText(for: .unavailable(reason: .unenrolledWithoutClone))
                == "This project isn't enrolled in Hydrangea, and has no remote to clone from.")
        #expect(
            NewChatComposer.destinationNoteText(
                for: .unavailable(reason: .projectContentPolicyExcluded))
                == "Hydrangea doesn't send this project's contents yet.")
        #expect(
            NewChatComposer.destinationNoteText(for: .unavailable(reason: .captureBudgetExceeded))
                == "This project’s Git history is too large to shard safely, and it has no publishable origin to clone.")
        #expect(
            NewChatComposer.destinationNoteText(for: .unavailable(reason: .noFreeHost))
                == "No host on your mesh is free right now.")
        #expect(
            NewChatComposer.destinationNoteText(
                for: .unavailable(reason: .identityConflict(hostName: "Mac mini")))
                == "A project on Mac mini conflicts with this one's identity, so Hydrangea can't set it up there.")
        #expect(
            NewChatComposer.destinationNoteText(
                for: .unavailable(reason: .hydrangeaNotReady(hostName: "Mac mini")))
                == "Hydrangea isn't ready to set up projects on Mac mini yet.")
    }

    /// A clone is Hydrangea's last resort, so the note says what kept Hydrangea from rebuilding
    /// the project. `noFreeHost` never explains a clone (a cloner *is* a free host).
    @Test func cloneNoteNamesWhyHydrangeaWasNotUsed() {
        func note(_ blocker: MeshDispatchUnavailableReason) -> String? {
            NewChatComposer.destinationNoteText(
                for: .cloner(hostName: "Mac mini", hydrangeaBlocker: blocker))
        }
        #expect(note(.noDecryptingHost)
            == "Mac mini will clone this repository first — no free host can decrypt its Hydrangea copy yet.")
        #expect(note(.identityConflict(hostName: "Studio"))
            == "Mac mini will clone this repository first — a project on Studio conflicts with this one's identity.")
        #expect(note(.hydrangeaNotReady(hostName: "Mac mini"))
            == "Mac mini will clone this repository first — Hydrangea isn't ready on Mac mini yet.")
        #expect(note(.noDurableProjectState)
            == "Mac mini will clone this repository first — there's no complete Hydrangea snapshot of it yet.")
        #expect(note(.captureBudgetExceeded)
            == "Mac mini will clone this repository first — its Git history is too large to shard safely.")
        #expect(note(.noFreeHost) == "Mac mini will clone this repository first.")
    }
}
