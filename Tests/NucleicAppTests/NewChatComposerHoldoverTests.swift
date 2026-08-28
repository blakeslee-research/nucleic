import Foundation
import Testing

@testable import NucleicApp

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
}
