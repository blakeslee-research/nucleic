import Foundation
import Testing

@testable import HydrangeaProtocol

/// The direct-attempt diagnostics (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §2.4, D1–D2): the outcome
/// model Mesh Info and the `mesh-direct` log read, the retry schedule, and the poke trigger.
struct DirectAttemptOutcomeTests {
    private func outcome(
        _ result: DirectAttemptOutcome.Result,
        local: DirectCandidateCounts? = DirectCandidateCounts(reflexive: 1, local: 1),
        remote: DirectCandidateCounts? = DirectCandidateCounts(ipv6: 1, reflexive: 1)
    ) -> DirectAttemptOutcome {
        DirectAttemptOutcome(
            role: .client, attempt: 1, finishedAt: Date(timeIntervalSince1970: 0),
            elapsedSeconds: 12.04, localNAT: .symmetric, remoteNAT: .cone,
            localCandidates: local, remoteCandidates: remote, result: result)
    }

    @Test func summaryNamesTheDirectKind() {
        #expect(outcome(.direct(.ipv6)).summary == "Direct over IPv6")
        #expect(outcome(.direct(.reflexive)).summary == "Direct (hole punch)")
        #expect(outcome(.direct(.local)).summary == "Direct over a local address")
        #expect(outcome(.direct(.ipv6)).succeeded)
    }

    @Test func failureSummaryCarriesNATAndIPv6() {
        let summary = outcome(.failed(.noRoundTrip)).summary
        #expect(summary == "Direct failed: no round trip within the time limit · NAT here symmetric, "
            + "peer cone · IPv6 on the peer only")
        #expect(!outcome(.failed(.noRoundTrip)).succeeded)
        // Without both offers, no IPv6 claim is made.
        #expect(!outcome(.failed(.noAnswer), remote: nil).summary.contains("IPv6"))
    }

    @Test func logFieldsCarryCountsButNoAddresses() {
        let fields = outcome(.failed(.noSelect(heardPeer: true))).logFields
        #expect(fields.contains("role=client"))
        #expect(fields.contains("result=failed.noSelect.heardPeer"))
        #expect(fields.contains("nat.local=symmetric"))
        #expect(fields.contains("cand.peer=v6:1,refl:1,lan:0"))
        #expect(fields.contains("elapsed=12.0s"))
    }

    @Test func declineReasonIsBounded() {
        let long = String(repeating: "x", count: 500)
        let o = outcome(.failed(.declined(long)))
        guard case .failed(.declined(let kept)) = o.result else {
            Issue.record("expected a decline")
            return
        }
        #expect(kept.count == DirectAttemptOutcome.maximumReasonLength)
    }

    @Test func outcomeRoundTripsThroughJSON() throws {
        for result: DirectAttemptOutcome.Result in [
            .direct(.reflexive), .failed(.declined("busy")), .failed(.noSelect(heardPeer: false)),
            .failed(.superseded),
        ] {
            let o = outcome(result)
            let decoded = try JSONDecoder().decode(
                DirectAttemptOutcome.self, from: JSONEncoder().encode(o))
            #expect(decoded == o)
        }
    }

    @Test func validatedEndpointMapsToTheOfferedKind() {
        let candidates = [
            DirectCandidate(kind: .reflexive, ip: "203.0.113.5", port: 4000),
            DirectCandidate(kind: .local, ip: "192.168.1.20", port: 4000),
            DirectCandidate(kind: .ipv6, ip: "2001:db8::1", port: 4001),
        ]
        #expect(DirectAttemptOutcome.kind(of: .v4(ip: "192.168.1.20", port: 4000), among: candidates) == .local)
        #expect(DirectAttemptOutcome.kind(of: .v4(ip: "203.0.113.5", port: 4000), among: candidates) == .reflexive)
        // A symmetric NAT's per-destination port matches nothing offered: still the punch.
        #expect(DirectAttemptOutcome.kind(of: .v4(ip: "203.0.113.5", port: 51000), among: candidates) == .reflexive)
        #expect(DirectAttemptOutcome.kind(of: .v6(ip: "2001:db8::9", port: 1), among: candidates) == .ipv6)
    }

    @Test func candidateCountsTallyByKind() {
        let counts = DirectCandidateCounts([
            DirectCandidate(kind: .ipv6, ip: "2001:db8::1", port: 1),
            DirectCandidate(kind: .local, ip: "10.0.0.2", port: 1),
            DirectCandidate(kind: .local, ip: "10.0.0.3", port: 1),
        ])
        #expect(counts == DirectCandidateCounts(ipv6: 1, reflexive: 0, local: 2))
        #expect(counts.total == 3)
    }

    @Test func retryScheduleIsQuickThenBacksOffToTheCeiling() {
        let s = DirectRetrySchedule()
        #expect(s.delay(afterFailures: 1) == .seconds(60))
        #expect(s.delay(afterFailures: 2) == .seconds(60))
        #expect(s.delay(afterFailures: 3) == .seconds(600))
        #expect(s.delay(afterFailures: 4) == .seconds(1200))
        #expect(s.delay(afterFailures: 5) == .seconds(2400))
        #expect(s.delay(afterFailures: 6) == .seconds(3600))
        #expect(s.delay(afterFailures: 40) == .seconds(3600))
    }

    @Test func triggerReportsAPokeAndATimeout() async {
        let trigger = DirectUpgradeTrigger()
        #expect(await trigger.wait(for: .milliseconds(20)) == false)
        // A poke that lands before the wait is not lost.
        trigger.poke()
        #expect(await trigger.wait(for: .seconds(10)) == true)
        // A poke during a wait ends it early.
        let clock = ContinuousClock()
        let start = clock.now
        Task {
            try? await Task.sleep(for: .milliseconds(50))
            trigger.poke()
        }
        #expect(await trigger.wait(for: .seconds(10)) == true)
        #expect(clock.now - start < .seconds(5))
    }

    @Test func triggerWaitEndsOnCancellation() async {
        let trigger = DirectUpgradeTrigger()
        let waiter = Task { await trigger.wait(for: .seconds(30)) }
        try? await Task.sleep(for: .milliseconds(50))
        waiter.cancel()
        #expect(await waiter.value == false)
    }

    @Test func replyBoxDropsStaleReplies() async {
        let box = DirectReplyBox()
        box.deliver(.decline("late, from the last attempt"))
        box.discardPending()
        #expect(await box.next(timeout: .milliseconds(20)) == nil)
        box.finish()
        #expect(box.isFinished)
    }
}
