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

    @Test func jitterStaysWithinTwentyPercentAndNeverPastTheCeiling() {
        let cap = Duration.seconds(30)
        for failures in 1...10 {
            let base = min(1.5 * Double(1 << (failures - 1)), 30)
            for jitter in stride(from: 0.0, through: 0.999, by: 0.111) {
                let value = seconds(
                    PeerRedialDamping.delay(consecutiveFailures: failures, cap: cap, jitter: jitter))
                #expect(value <= 30 + 1e-9)
                #expect(value >= base * 0.8 - 1e-9)
                #expect(value <= base * 1.2 + 1e-9)
            }
        }
        // The band is real: the extremes differ.
        let low = PeerRedialDamping.delay(consecutiveFailures: 3, cap: cap, jitter: 0)
        let high = PeerRedialDamping.delay(consecutiveFailures: 3, cap: cap, jitter: 0.9999)
        #expect(low < high)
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

    private func lanList(_ count: Int) -> [PeerEndpoint] {
        (0..<count).map { .lan(host: "10.0.0.\($0)", port: 43763) }
    }

    @Test func aListWithinTheBudgetComesBackWhole() {
        let list = lanList(5) + [relay]
        let result = PeerRedialDamping.budgeted(list, welcomed: nil, cursor: 3)
        #expect(result.endpoints == list)
        #expect(result.cursor == 3)
    }

    @Test func theWelcomedEndpointComesFirstThenRelayThenARotatingLANWindow() {
        let lan = lanList(16)
        let list = lan + [relay]
        let first = PeerRedialDamping.budgeted(list, welcomed: lan[9], cursor: 0)
        #expect(first.endpoints.count == PeerRedialDamping.cycleEndpointBudget)
        #expect(first.endpoints.first == lan[9])
        #expect(first.endpoints.contains(relay))
        // 6 = welcomed + relay + 4 LAN, taken from the cursor in planned order, welcomed not twice.
        #expect(first.endpoints.filter { $0 == lan[9] }.count == 1)
        #expect(Array(first.endpoints.dropFirst().prefix(4)) == Array(lan[0..<4]))
        #expect(first.cursor == 4)
        let second = PeerRedialDamping.budgeted(list, welcomed: lan[9], cursor: first.cursor)
        #expect(Array(second.endpoints.dropFirst().prefix(4)) == Array(lan[4..<8]))
    }

    @Test func theRotationWrapsAndTheCursorIsAlwaysInRange() {
        let lan = lanList(7)
        var cursor = 5
        for _ in 0..<20 {
            let result = PeerRedialDamping.budgeted(lan, welcomed: nil, cursor: cursor)
            #expect(result.endpoints.count == PeerRedialDamping.cycleEndpointBudget)
            #expect((0..<7).contains(result.cursor))
            cursor = result.cursor
        }
        let wrapped = PeerRedialDamping.budgeted(lan, welcomed: nil, cursor: 5)
        #expect(wrapped.endpoints.contains(lan[5]))
        #expect(wrapped.endpoints.contains(lan[0]))
    }

    @Test func tailnetAndRelayAreKeptAndOneLANSlotAlwaysRemains() {
        let lan = lanList(12)
        let list = lan + [tailnet, relay]
        for budget in [3, 6] {
            let result = PeerRedialDamping.budgeted(list, welcomed: lan[2], cursor: 0, budget: budget)
            #expect(result.endpoints.count <= budget)
            #expect(result.endpoints.first == lan[2])
            #expect(result.endpoints.contains { $0 != lan[2] && isPlainLAN($0) })
        }
        let wide = PeerRedialDamping.budgeted(list, welcomed: nil, cursor: 0)
        #expect(wide.endpoints.contains(tailnet) && wide.endpoints.contains(relay))
    }

    @Test func aWelcomedEndpointThatIsNoLongerACandidateIsIgnored() {
        let lan = lanList(10)
        let gone = PeerEndpoint.lan(host: "192.168.9.9", port: 1)
        let result = PeerRedialDamping.budgeted(lan, welcomed: gone, cursor: 0)
        #expect(!result.endpoints.contains(gone))
        #expect(result.endpoints.count == PeerRedialDamping.cycleEndpointBudget)
    }

    @Test func theBudgetNarrowsOnceThePeerIsPlainlyDown() {
        #expect(PeerRedialDamping.budget(afterFailedCycles: 1) == 6)
        #expect(PeerRedialDamping.budget(afterFailedCycles: 3) == 6)
        #expect(PeerRedialDamping.budget(afterFailedCycles: 4) == 3)
        #expect(PeerRedialDamping.budget(afterFailedCycles: 40) == 3)
    }

    private func isPlainLAN(_ endpoint: PeerEndpoint) -> Bool {
        if case .lan = endpoint { return true }
        return false
    }

    // MARK: Fake-clock simulation of the whole loop

    /// The redial loop on a fake clock, built from the same pure pieces `PeerClient.manage` uses:
    /// a cycle dials its endpoints in series (a dead LAN address costs `lanTimeout`, a relay with
    /// nobody in the room `relayCost`), then waits the damped delay.
    private struct Simulation {
        var lan: [PeerEndpoint]
        var relay: PeerEndpoint?
        var welcomed: PeerEndpoint?
        /// When the peer is listening again (seconds on the fake clock).
        var upAt: Double
        /// What answers once it is up.
        var reachable: [PeerEndpoint]
        var lanTimeout = 4.0
        var relayCost = 0.55
        var jitter = 0.5
        var cap = Duration.seconds(30)

        struct Outcome {
            var cycleSizes: [Int] = []
            var delays: [Double] = []
            var dialTimes: [Double] = []
            var dialed: [PeerEndpoint] = []
            var connectedAt: Double?
        }

        func run(until horizon: Double) -> Outcome {
            var out = Outcome()
            var now = 0.0
            var failures = 0
            var cursor = 0
            let full = lan + (relay.map { [$0] } ?? [])
            while now < horizon, out.connectedAt == nil {
                var endpoints = full
                if failures > 0 {
                    let budgeted = PeerRedialDamping.budgeted(
                        full, welcomed: welcomed, cursor: cursor,
                        budget: PeerRedialDamping.budget(afterFailedCycles: failures))
                    endpoints = budgeted.endpoints
                    cursor = budgeted.cursor
                }
                out.cycleSizes.append(endpoints.count)
                for endpoint in endpoints {
                    out.dialTimes.append(now)
                    out.dialed.append(endpoint)
                    if now >= upAt, reachable.contains(endpoint) {
                        out.connectedAt = now
                        return out
                    }
                    if case .relay = endpoint { now += relayCost } else { now += lanTimeout }
                }
                failures = PeerRedialDamping.consecutiveFailures(after: failures, sessionLived: nil)
                let delay = seconds(PeerRedialDamping.delay(
                    consecutiveFailures: failures, cap: cap, jitter: jitter))
                out.delays.append(delay)
                now += delay
            }
            return out
        }
    }

    private func makeSimulation(
        upAt: Double, reachable: [PeerEndpoint]? = nil, welcomedIndex: Int? = 3,
        jitter: Double = 0.5
    ) -> Simulation {
        let lan = lanList(16)
        let relay = relay
        return Simulation(
            lan: lan, relay: relay, welcomed: welcomedIndex.map { lan[$0] }, upAt: upAt,
            reachable: reachable ?? [lan[3], relay], jitter: jitter)
    }

    @Test func aDownPeerIsDialedInShrinkingCyclesWithGrowingGaps() {
        // The 1032 shape: 16 stale LAN addresses and a relay with nobody in the room, for 271 s.
        let down = makeSimulation(upAt: .infinity, reachable: [])
        let out = down.run(until: 271)
        // The first cycle is the whole list (17, as in the soak); later ones are budgeted.
        #expect(out.cycleSizes.first == 17)
        #expect(Array(out.cycleSizes.dropFirst().prefix(3)) == [6, 6, 6])
        #expect(out.cycleSizes.dropFirst(4).allSatisfy { $0 <= PeerRedialDamping.deepEndpointBudget })
        #expect(Array(out.delays.prefix(6)) == [1.5, 3, 6, 12, 24, 30])
        #expect(out.delays.allSatisfy { $0 <= 30 })
        // 70 in the soak; far fewer dials, and the 271 s tail is quiet.
        #expect(out.dialed.count < 50)
        let tail = out.dialTimes.filter { $0 >= 150 }.count
        #expect(tail <= 12)
        // Every stale address still gets its turn across cycles.
        for address in down.lan { #expect(out.dialed.contains(address)) }
    }

    @Test func aPeerThatComesBackIsReconnectedWithinAMinute() {
        // The host's listener returns at every offset across ten minutes. Through its remembered
        // endpoint or the relay, the next cycle reaches it: at most the 30 s ceiling plus one
        // narrowed cycle (~9 s) plus the position inside that cycle.
        for upAt in stride(from: 1.0, through: 600.0, by: 3.7) {
            for jitter in [0.0, 0.5, 0.999] {
                let out = makeSimulation(upAt: upAt, jitter: jitter).run(until: 700)
                let connected = out.connectedAt
                #expect(connected != nil, "up at \(upAt)")
                if let connected {
                    #expect(connected - upAt <= 60, "up at \(upAt) reconnected at \(connected)")
                }
            }
        }
    }

    @Test func aPeerBackOnlyOnTheRelayIsReachedWithinAMinuteToo() {
        // Every remembered LAN address went stale; only the relay answers.
        let sim = makeSimulation(upAt: 200, reachable: [relay], welcomedIndex: 3)
        let out = sim.run(until: 700)
        #expect(out.connectedAt != nil)
        #expect((out.connectedAt ?? .infinity) - 200 <= 60)
    }

    @Test func aPeerBackOnAnAddressItDidNotHaveBeforeIsReachedByTheRotation() {
        // Reachable only at LAN address #11, which is neither the welcomed one nor first, and only
        // after the first (whole-list) cycle ended at ~66 s.
        let lan = lanList(16)
        let sim = makeSimulation(upAt: 70, reachable: [lan[11]], welcomedIndex: 3)
        let out = sim.run(until: 2_000)
        #expect(out.connectedAt != nil)
        // Rotation, not luck: windows of four cover it in the fourth cycle.
        #expect(out.cycleSizes.count == 4)
    }

    // MARK: The live loop

    private func downClient(
        lanCount: Int, cap: Duration
    ) async -> (PeerClient, LoopbackPeerDialer) {
        let hostIdentity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        await store.upsert(PairedDevice(
            deviceID: hostIdentity.hostID, label: "Mac A",
            staticPublicKey: hostIdentity.staticPublicKey, scope: .control, pairedAt: Date(),
            kind: .mac, capabilities: .hostAndAgents,
            addresses: PeerAddresses(
                lanCandidates: (0..<lanCount).map {
                    WireLANEndpoint(host: "stale-\($0).local", port: 41000)
                })))
        let dialer = LoopbackPeerDialer()  // no route: every dial fails at once
        let client = PeerClient(
            identity: DeviceIdentity(), store: store, dialer: dialer,
            config: PeerClient.Config(
                deviceID: "mac-b", deviceLabel: "Mac B",
                maxReconnectDelay: cap, idleRecheckDelay: .milliseconds(50)))
        await client.setRedialJitterSource { 0.5 }
        return (client, dialer)
    }

    @Test func theLiveLoopDialsTheWholeListOnceThenABudgetedRotation() async throws {
        let (client, dialer) = await downClient(lanCount: 10, cap: .milliseconds(20))
        _ = await client.start()
        // 10 (whole list), then 6, 6, 6 budgeted, then 3 once the peer is plainly down.
        let expected = 10 + 6 + 6 + 6 + 3
        let reached = await poll(timeout: .seconds(10)) {
            dialer.dialed.count >= expected ? [true] : []
        }
        #expect(reached == [true])
        let dialed = dialer.dialed
        let host = { (endpoint: PeerEndpoint) -> String in
            if case .lan(let host, _) = endpoint { return host }
            return ""
        }
        let names = dialed.map(host)
        // h3-sdk-fix-6-r2 (h3-sdk-linux-1 F-MESH): on a slow machine the poll can end short; the expectation above has
        // then failed, and slicing past the end would trap and kill the whole test process. Stop here instead.
        guard names.count >= expected else {
            await client.stop()
            return
        }
        let stale = { (index: Int) in "stale-\(index).local" }
        #expect(Array(names[0..<10]) == (0..<10).map(stale))
        #expect(Array(names[10..<16]) == [0, 1, 2, 3, 4, 5].map(stale))
        // The rotation window wraps; the cycle keeps the planned order of what it selected.
        #expect(Array(names[16..<22]) == [0, 1, 6, 7, 8, 9].map(stale))
        #expect(Array(names[22..<28]) == [2, 3, 4, 5, 6, 7].map(stale))
        #expect(Array(names[28..<31]) == [0, 8, 9].map(stale))
        await client.stop()
    }

    private func waitForSleep(_ client: PeerClient) async -> Bool {
        let sleeping = await poll(timeout: .seconds(5)) { await client.redialBackoffSleeping }
        return sleeping.count == 1
    }

    @Test func aSecondPathChangeSoonAfterTheFirstDoesNotWakeTheBackoff() async throws {
        let (client, dialer) = await downClient(lanCount: 1, cap: .seconds(60))
        _ = await client.start()
        let two = await poll(timeout: .seconds(5)) { dialer.dialed.count >= 2 ? [true] : [] }
        #expect(two == [true])
        #expect(await waitForSleep(client))

        // The first change takes effect: the sleep ends and the loop dials again.
        let before = dialer.dialed.count
        await client.networkPathChanged()
        let dialedAgain = await poll(timeout: .seconds(3)) {
            dialer.dialed.count > before ? [true] : []
        }
        #expect(dialedAgain == [true])
        #expect(await waitForSleep(client))

        // A flapping interface: the second change inside the floor leaves the sleep alone.
        let afterFirst = dialer.dialed.count
        await client.networkPathChanged()
        try await Task.sleep(for: .milliseconds(400))
        #expect(dialer.dialed.count == afterFirst)
        #expect(await client.redialBackoffSleeping.count == 1)

        // A wake always does.
        await client.refreshAfterWake(reconnectStaleTransports: false)
        let afterWake = await poll(timeout: .seconds(3)) {
            dialer.dialed.count > afterFirst ? [true] : []
        }
        #expect(afterWake == [true])
        await client.stop()
    }
}

private func seconds(_ duration: Duration) -> Double {
    let parts = duration.components
    return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
}
