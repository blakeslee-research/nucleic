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

}
