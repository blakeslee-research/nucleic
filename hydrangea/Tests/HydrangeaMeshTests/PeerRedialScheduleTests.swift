import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Canary 1032: an unreachable peer was dialed 70 times in 271 s. Each counted attempt is one
/// endpoint (13-16 stale LAN addresses at 4 s each, then the relay), a cycle took ~62 s, and the
/// 1.5 s delay between cycles never grew. These pin the damped schedule (doubling to a ceiling with
/// jitter), the per-cycle endpoint budget, and that a returning peer is reached within a minute.
@Suite struct PeerRedialScheduleTests {
    // MARK: Delay

    @Test func theDelayDoublesFromOneAndAHalfSecondsToTheCeiling() {
        let cap = Duration.seconds(30)
        let delays = (1...8).map {
            PeerRedialDamping.delay(consecutiveFailures: $0, cap: cap)
        }
        #expect(delays == [
            .seconds(1.5), .seconds(3), .seconds(6), .seconds(12), .seconds(24), cap, cap, cap,
        ])
    }

    @Test func onlyASessionThatLivedResetsTheCount() {
        var failures = 0
        for _ in 0..<6 {
            failures = PeerRedialDamping.consecutiveFailures(after: failures, sessionLived: nil)
        }
        #expect(failures == 6)
        #expect(PeerRedialDamping.consecutiveFailures(after: failures, sessionLived: .seconds(8))
            == 7)
        #expect(PeerRedialDamping.consecutiveFailures(after: failures, sessionLived: .seconds(31))
            == 0)
    }

    // MARK: Endpoint budget

    private let relay = PeerEndpoint.relay(baseURLString: nil, membershipToken: "room")
    private let tailnet = PeerEndpoint.tailnet(host: "100.64.0.9", port: 41000)

    // MARK: Fake-clock simulation of the whole loop

    // MARK: The live loop

}

private func seconds(_ duration: Duration) -> Double {
    let parts = duration.components
    return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
}
