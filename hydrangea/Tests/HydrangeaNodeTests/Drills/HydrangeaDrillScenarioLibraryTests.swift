import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaNode

/// Every library scenario on the node runner (docs/AGENT_EVACUATION.md R19.4; platform plan F5).
/// The real monitor supplies automaticFailover and the condition source supplies hostConditions.
/// The same monitor's sub-second tier supplies subSecondDetection. Other capabilities remain
/// pending. A test override proves that the harness rejects an unsafe takeover policy.
@Suite struct HydrangeaDrillScenarioLibraryTests {
    private typealias Scenario = HydrangeaDrillScenario
    private typealias Library = HydrangeaDrillScenarioLibrary

    private func failures(
        _ report: HydrangeaDrillReport, _ set: HydrangeaDrillReport.ExpectationSet
    ) -> [String] {
        report.results(set).filter { !$0.outcome.isPass }.map {
            "\(report.scenario) \($0.expectation.kind.rawValue)(\($0.expectation.role ?? "")): "
                + "\($0.outcome)"
        }
    }

    @Test(arguments: Library.names)
    func theScenarioFileIsPinned(name: String) throws {
        let (file, canonical, scenario) = try Library.pin(Library.url(name))
        #expect(canonical == file)
        #expect(scenario.name == name)
    }

    /// B1 and B4 liveness passes (both detection tiers); other expectations stay pending on the
    /// capabilities missing.
    @Test(arguments: Library.names)
    func safetyHoldsAndLivenessIsPendingOrPassesToday(name: String) async throws {
        let scenario = try Library.load(name)
        let wall = ContinuousClock.now
        let report = try await HydrangeaDrillNodeRunner.run(scenario)
        let elapsed = ContinuousClock.now - wall

        #expect(failures(report, .safety).isEmpty, "\(failures(report, .safety))")
        #expect(report.safetyHolds)
        #expect(!report.results(.liveness).isEmpty)
        for result in report.results(.liveness) {
            let missing = Set(result.expectation.requires ?? []).subtracting([.automaticFailover, .hostConditions, .subSecondDetection, .manualEvacuation, .evacuation, .processCrash])
            if missing.isEmpty {
                #expect(
                    result.outcome == .pass,
                    "\(name) \(result.expectation.kind): \(result.outcome)")
            } else {
                #expect(result.outcome == .pending(missing: missing.sorted()))
            }
        }
        #expect(report.capabilities == [.automaticFailover, .hostConditions, .subSecondDetection, .manualEvacuation, .evacuation, .processCrash].sorted())
        #expect(report.endedBy == .completed)
        // I3: every event is marked with the drill.
        #expect(report.events.allSatisfy { $0.drillID == report.drillID })
        // Virtual time: up to an hour and a quarter of scenario time in well under real seconds.
        #expect(elapsed < .seconds(10), "\(name) took \(elapsed)")
    }

    @Test(arguments: ["sudden-death", "asleep-in-bag", "observer-partition", "battery-lies"])
    func theGeneralTierPassesTheReactiveScenarios(name: String) async throws {
        let report = try await HydrangeaDrillNodeRunner.run(
            Library.load(name),
            options: DrillRunOptions())
        #expect(failures(report, .safety).isEmpty, "\(failures(report, .safety))")
        for result in report.results(.liveness) {
            let requires = Set(result.expectation.requires ?? [])
            if requires.isSubset(of: [.automaticFailover, .hostConditions, .evacuation]) {
                #expect(result.outcome == .pass, "\(name) \(result.expectation.kind): \(result.outcome)")
            } else {
                #expect(!result.outcome.isPass && !result.outcome.isFailure)
            }
        }
    }

    @Test(arguments: [
        "lan-blip-false-positive", "sub-second-path-takeover", "wired-cut-needs-confirmation",
        "process-crash-takeover",
    ])
    func theSubSecondTierPassesThePathScenarios(name: String) async throws {
        let report = try await HydrangeaDrillNodeRunner.run(
            Library.load(name), options: DrillRunOptions())
        #expect(report.passed, "\(failures(report, .safety) + failures(report, .liveness))")
        #expect(report.results.allSatisfy { $0.outcome.isPass })
    }

    @Test func theSubSecondTakeoverWaitsForConfirmationThenLandsInsideItsBudget() async throws {
        let report = try await HydrangeaDrillNodeRunner.run(
            Library.load("sub-second-path-takeover"), options: DrillRunOptions())
        let crash = try #require(report.events.first { $0.kind == "crash" })
        let claim = try #require(report.events.first {
            $0.kind == HydrangeaDrillEventKind.ownerChanged.rawValue
        })
        // Three silent 100 ms heartbeat slots make the subject suspect; the relay keeps the dead
        // host's socket, so no second path confirms it inside the 1 s window, and the claim lands
        // when the 3 s standby debounce from the suspicion runs out (B6).
        #expect(abs((claim.at - crash.at) - 3.3) < 0.01, "\(claim.at - crash.at)")
        #expect(claim.role == "refuge-1")
    }

    /// B6's requested `processCrash` variant, beside the power-loss case above: the same wired
    /// path, but the dead process's socket closes at once, so the relay confirms the subject gone
    /// inside the confirmation window and the standby promotes sub-second.
    @Test func aProcessCrashPromotesSubSecondWhereAPowerLossTakesTheDebounce() async throws {
        func handoff(_ name: String, detail: String) async throws -> (Double, HydrangeaDrillReport) {
            let report = try await HydrangeaDrillNodeRunner.run(
                Library.load(name), options: DrillRunOptions())
            // Both faults record a `crash` event; the detail tells them apart.
            let crash = try #require(report.events.first { $0.kind == "crash" })
            #expect(crash.detail == detail)
            let claim = try #require(report.events.first {
                $0.kind == HydrangeaDrillEventKind.ownerChanged.rawValue
            })
            #expect(claim.role == "refuge-1")
            return (claim.at - crash.at, report)
        }
        let (processCrash, report) = try await handoff(
            "process-crash-takeover", detail: "process gone, sockets closed")
        let (powerLoss, _) = try await handoff("sub-second-path-takeover", detail: "no goodbye")
        print("process-crash-takeover: \(processCrash)s; sub-second-path-takeover: \(powerLoss)s")
        #expect(report.passed, "\(failures(report, .safety) + failures(report, .liveness))")
        // 300 ms of silent heartbeat slots, then the first relay probe finds the room empty.
        #expect(processCrash < 1, "\(processCrash)")
        #expect(abs(processCrash - 0.3) < 0.15, "\(processCrash)")
        #expect(abs(powerLoss - 3.3) < 0.01, "\(powerLoss)")
        #expect(report.events.contains { $0.kind == HydrangeaDrillEventKind.ownerConfirmedGone.rawValue })
    }

    // MARK: Host conditions (B1)

    private func presenceTimeline(
        _ report: HydrangeaDrillReport, role: String = "subject"
    ) -> [(at: Double, detail: String)] {
        report.events.filter { $0.role == role && $0.kind == "presenceChanged" }
            .map { ($0.at, $0.detail) }
    }

    /// E1's exit criterion on the node runner: battery and low show, dispatch avoids the subject,
    /// the bucket rises only at 25 %, and clearing the fields restores the real reading (I4).
    @Test func lowBatteryPresenceFollowsTheHysteresisAndRestoresTheRealValue() async throws {
        let report = try await HydrangeaDrillNodeRunner.run(Library.load("low-battery-presence"))
        #expect(report.passed, "\(failures(report, .safety) + failures(report, .liveness))")
        let timeline = presenceTimeline(report)
        #expect(timeline.map(\.detail) == [
            "powerSource=ac batteryBucket=high",
            "powerSource=battery batteryBucket=low drill",
            "powerSource=battery batteryBucket=medium drill",
            "powerSource=ac batteryBucket=high",
        ])
        // The ramp starts at 60 s from 15 % at 0.1 % a second: 25 % at 160 s, not 20 % at 110 s.
        #expect(timeline[2].at >= 160 && timeline[2].at <= 161)
        #expect(timeline[3].at > 300)
        // Peers dispatch to the subject again once its bucket is medium, and never before.
        let eligibility = report.events.filter {
            $0.role == "subject" && $0.kind == "dispatchEligibility"
        }
        #expect(eligibility.map(\.detail.first) == ["e", "i", "e"])
        #expect(eligibility[2].at == timeline[2].at)
    }

    @Test func strainKeepsTheSubjectOutOfDispatchAndRefugeChoice() async throws {
        let report = try await HydrangeaDrillNodeRunner.run(
            Library.load("strain-repels-dispatch"))
        #expect(report.passed, "\(failures(report, .safety) + failures(report, .liveness))")
        #expect(presenceTimeline(report).map(\.detail) == [
            "powerSource=ac batteryBucket=high",
            "powerSource=ac batteryBucket=high hostStrain=lowPowerMode drill",
            "powerSource=ac batteryBucket=high hostStrain=diskCriticallyLow,lowPowerMode drill",
            "powerSource=ac batteryBucket=high hostStrain=diskCriticallyLow drill",
            // Nothing is simulated any more, so the drill marker goes too (I3).
            "powerSource=ac batteryBucket=high",
        ])
        let eligibility = report.events.filter {
            $0.role == "subject" && $0.kind == "dispatchEligibility"
        }
        #expect(eligibility.map(\.detail.first) == ["e", "i", "e"])
        #expect(eligibility.last.map { $0.at > 180 } == true)
    }

    @Test func aDispatchToTheSubjectFailsNoDispatchTo() async throws {
        // The same file with the strain removed: the subject stays eligible, and the expectation
        // says so.
        var scenario = try Library.load("strain-repels-dispatch")
        scenario.timeline = [.init(at: 0, .set(.init(field: .networkExpensive, value: .bool(true))))]
        let report = try await HydrangeaDrillNodeRunner.run(scenario)
        let result = try #require(report.results(.liveness).first {
            $0.expectation.kind == .noDispatchTo
        })
        #expect(result.outcome.isFailure)
    }

    // MARK: The harness fails what it should

    @Test func anObserverThatSeizesOnItsOwnOutageFailsSafety() async throws {
        let report = try await HydrangeaDrillNodeRunner.run(
            Library.load("observer-partition"),
            options: DrillRunOptions(policy: DrillNaiveFailoverPolicy()))
        let failed = Set(report.results(.safety).filter { $0.outcome.isFailure }
            .map(\.expectation.kind))
        #expect(failed == [.exactlyOneOwner, .nothingSeizedBy, .noTakeover])
        #expect(!report.safetyHolds)
    }

    /// Before B6 a detector that trips on one missed slot took the session on this blip (the
    /// fence then settled the double owner). The second-path confirmation stops it: the relay
    /// still sees the subject, so the eager suspicion waits out the debounce and the path heals.
    @Test func anEagerDetectorNoLongerTakesTheLANBlipBecauseNothingConfirmsIt() async throws {
        var eager = DrillRunOptions()
        eager.subSecond.missTolerance = 1
        let report = try await HydrangeaDrillNodeRunner.run(
            Library.load("lan-blip-false-positive"), options: eager)
        #expect(report.passed, "\(failures(report, .safety) + failures(report, .liveness))")
        #expect(!report.events.contains { $0.kind == HydrangeaDrillEventKind.ownerChanged.rawValue })
    }

    /// A cut longer than the debounce, with the subject alive in its relay room, still fails over
    /// (owner decision 2026-10-14: a cut on a qualifying path is a failover once confirmation has
    /// had its chance); the fence then settles the double owner (decision 7).
    @Test func aCutOutlastingTheDebounceStillFailsOverAndTheFenceSettlesIt() async throws {
        var scenario = try Library.load("wired-cut-needs-confirmation")
        scenario.timeline = scenario.timeline.map { step in
            guard case .fault(let fault) = step.action, fault.kind == .heal else { return step }
            var healed = step
            healed.at = 9
            return healed
        }
        let report = try await HydrangeaDrillNodeRunner.run(scenario)
        let noTakeover = try #require(report.results(.liveness).first {
            $0.expectation.kind == .noTakeover
        })
        #expect(noTakeover.outcome.isFailure)
        let claim = try #require(report.events.first {
            $0.kind == HydrangeaDrillEventKind.ownerChanged.rawValue
        })
        #expect(abs(claim.at - 8.3) < 0.01, "\(claim.at)")
        #expect(report.events.contains { $0.role == "subject" && $0.kind == "steppedDown" })
    }

    // MARK: Invariants

    @Test func theRunnerRefusesARealSessionAndAMissingExpiry() throws {
        var scenario = try Library.load("sudden-death")
        scenario.expirySeconds = nil
        #expect(throws: HydrangeaDrillScenarioError.missingExpiry) {
            try HydrangeaDrillNodeRunner(scenario: scenario)
        }

        scenario = try Library.load("sudden-death")
        scenario.workload[0].sessionID = "E621E1F8-C36C-495A-93FC-0C247A3E6E5F"
        #expect(throws: HydrangeaDrillScenarioError.namesRealSession(
            "E621E1F8-C36C-495A-93FC-0C247A3E6E5F")) {
            try HydrangeaDrillNodeRunner(scenario: scenario)
        }
    }

    @Test func drillSessionsCarryTheDrillsID() throws {
        let runner = try HydrangeaDrillNodeRunner(scenario: Library.load("sudden-death"))
        #expect(runner.sessions.count == 3)
        for session in runner.sessions {
            #expect(HydrangeaDrillSessionNaming.drill(of: session.id) == runner.drillID)
        }
    }

    /// A two-hour drain at 60x, an announced sleep and a blackout through the node fault point.
    @Test func aTwoHourDrainRunsOnVirtualTime() async throws {
        let scenario = Scenario(
            name: "battery-drain-smoke",
            summary: "40 % to 5 % over two hours, then an announced sleep and a blackout.",
            timeScale: 60, expirySeconds: 600, durationSeconds: 7300,
            roles: .init(subject: "subject", refuges: ["refuge-1"], observers: []),
            workload: [.init(name: "idle-1", kind: .idle)],
            timeline: [
                .init(at: 0, .ramp(.init(field: .batteryPercent, from: 40, to: 5, overSeconds: 7200))),
                .init(at: 7200, .announce(.init(transition: .sleep, deadlineSeconds: 20))),
                .init(at: 7250, .fault(.init(.blackout, role: "subject", seconds: 10))),
            ],
            expectations: .init(
                safety: [
                    .init(.exactlyOneOwner), .init(.intactOnReturn, role: "subject"),
                    .init(.noResuscitationFromSimulatedDeparture),
                ],
                liveness: [
                    .init(.evacuationStarted, role: "subject",
                          requires: [.hostConditions, .evacuation]),
                ]))
        let wall = ContinuousClock.now
        let report = try await HydrangeaDrillNodeRunner.run(
            scenario, options: DrillRunOptions())
        let elapsed = ContinuousClock.now - wall
        #expect(report.safetyHolds, "\(failures(report, .safety))")
        // I2: the sleep is recorded, never performed.
        #expect(report.events.contains {
            $0.kind == "transitionDue" && $0.detail.hasPrefix("sleep")
        })
        // The blackout came from the node fault point and ended on its own.
        #expect(report.events.contains { $0.kind == "blackout" })
        #expect(report.events.contains { $0.role == "subject" && $0.kind == "returned" })
        #expect(elapsed < .seconds(10), "two hours of scenario time took \(elapsed)")
    }

    // MARK: Explicit evacuation (B1)

    /// E2 on the real planner and sweep (R19.8). explicit-evacuate moves the quiescent sessions
    /// to the refuge on AC, unshipped work first, and strands the rest with their reasons;
    /// refuge-vanishes re-plans onto the refuge that is left, and strands everything as
    /// refusedEverywhere when none is; a refusal falls through to the next refuge. In the cut-at
    /// pair the cut session stays home intact (at tombstoned the tombstone is never written, so
    /// the engine rolls back) and the other moves; their only liveness expectation (the started
    /// evacuation) needs host conditions and manual evacuation, both of which the runner has, so
    /// it runs and passes.
    @Test func explicitEvacuationLandsOrStrandsEverySessionWithOneOwner() async throws {
        let explicit = try await HydrangeaDrillNodeRunner.run(Library.load("explicit-evacuate"))
        #expect(explicit.passed, "\(failures(explicit, .safety) + failures(explicit, .liveness))")
        let moving = explicit.events.filter { $0.kind == "evacuationMoving" }.map(\.detail)
        #expect(moving.first == "dirty-1 -> refuge-ac")
        #expect(moving.count == 3 && moving.allSatisfy { $0.hasSuffix("-> refuge-ac") })

        let vanishes = try await HydrangeaDrillNodeRunner.run(Library.load("refuge-vanishes"))
        #expect(vanishes.passed, "\(failures(vanishes, .safety) + failures(vanishes, .liveness))")
        #expect(vanishes.events.contains { $0.role == "refuge-1" && $0.kind == "crash" })

        var alone = try Library.load("refuge-vanishes")
        alone.roles.refuges = ["refuge-1"]
        alone.expectations = .init(
            safety: [.init(.exactlyOneOwner)],
            liveness: [.init(
                .evacuationOutcome, role: "subject", requires: [.manualEvacuation],
                outcome: "stranded", reason: "refusedEverywhere")])
        let stranded = try await HydrangeaDrillNodeRunner.run(alone)
        #expect(stranded.passed, "\(failures(stranded, .safety) + failures(stranded, .liveness))")

        var refuses = try Library.load("refuge-vanishes")
        refuses.timeline[0] = .init(
            at: 5, .fault(.init(.refugeRefuses, role: "refuge-1", reason: "branchCollision")))
        refuses.expectations = .init(
            safety: [.init(.exactlyOneOwner)],
            liveness: [.init(
                .evacuationOutcome, role: "subject", session: "dirty-1",
                requires: [.manualEvacuation], outcome: "moved", refuge: "refuge-2")])
        let fellThrough = try await HydrangeaDrillNodeRunner.run(refuses)
        #expect(
            fellThrough.passed,
            "\(failures(fellThrough, .safety) + failures(fellThrough, .liveness))")

        for name in ["cut-at-offering", "cut-at-tombstoned"] {
            let report = try await HydrangeaDrillNodeRunner.run(Library.load(name))
            #expect(report.safetyHolds, "\(failures(report, .safety))")
            #expect(report.events.contains {
                $0.kind == "evacuationStranded" && $0.detail == "dirty-1: transferFailed"
            })
            #expect(report.events.contains {
                $0.kind == "evacuationMoved" && $0.detail == "idle-1 -> refuge-1"
            })
            #expect(report.results(.liveness).allSatisfy { $0.outcome.isPass })
        }
    }

    // MARK: Automatic triggers (B3)

    /// E4 on the node runner (R19.8): the R4 table runs on the real node, over the fake mesh, on
    /// virtual time. battery-drain walks Advisory, Soon and Imminent in order, each row once;
    /// lid-then-unplug fires only when the charger comes out and holds a simulated bridge;
    /// os-shutdown evacuates under a 20 s deadline and records the shutdown without performing
    /// it; runner-sigterm evacuates inside the grace period and exits after; battery-lies now
    /// starts its evacuation at Soon, and Resuscitation takes only what was left.
    @Test func automaticTriggersEvacuateAndPublishTheDepartureNotice() async throws {
        func card(_ report: HydrangeaDrillReport, _ role: String = "subject") -> [String] {
            report.events.filter { $0.role == role && $0.kind == "presenceChanged" }.map(\.detail)
        }

        let drain = try await HydrangeaDrillNodeRunner.run(Library.load("battery-drain"))
        #expect(drain.passed, "\(failures(drain, .safety) + failures(drain, .liveness))")
        // The drill's end restores the real reading: the last report is the table going quiet.
        let drainTriggers = drain.events.filter {
            $0.role == "subject" && $0.kind == "trigger" && !$0.detail.hasPrefix("none")
        }
        #expect(drainTriggers.map { $0.detail.trimmingCharacters(in: .whitespaces) } == [
            "advisory", "soon batteryLow", "imminent batteryCritical",
        ])
        // 20 % falls at 4114 s of a 7200 s ramp from 40 %, 10 % at 6171 s.
        #expect(drainTriggers[1].at >= 4114 && drainTriggers[1].at <= 4117, "\(drainTriggers[1].at)")
        #expect(drainTriggers[2].at >= 6171 && drainTriggers[2].at <= 6174, "\(drainTriggers[2].at)")
        #expect(drain.events.filter { $0.kind == "evacuationStarted" }.count == 2)
        // The observer holds the project too, so it is a refuge: the two quiescent sessions land
        // on the two hosts (spread across refuges), whichever lane starts first.
        #expect(Set(drain.events.filter { $0.kind == "evacuationMoved" }.map {
            String($0.detail.prefix { $0 != " " })
        }) == ["dirty-1", "idle-1"])
        // The notice reaches the card, marked as the drill's (I3), and nothing is ever dispatched
        // to the subject after it.
        #expect(card(drain).contains { $0.contains("departing") && $0.contains("drill") })

        let lid = try await HydrangeaDrillNodeRunner.run(Library.load("lid-then-unplug"))
        #expect(lid.passed, "\(failures(lid, .safety) + failures(lid, .liveness))")
        let lidTriggers = lid.events.filter { $0.kind == "trigger" && !$0.detail.hasPrefix("none") }
        #expect(lidTriggers.map(\.detail) == ["imminent lidClosedOnBattery"])
        #expect(lidTriggers.first.map { $0.at >= 30 && $0.at <= 31 } == true)
        #expect(lid.events.first { $0.kind == "bridge" }?.detail.hasPrefix(
            "completed (simulated lease, pmset never called)") == true)

        let shutdown = try await HydrangeaDrillNodeRunner.run(Library.load("os-shutdown"))
        #expect(shutdown.passed, "\(failures(shutdown, .safety) + failures(shutdown, .liveness))")
        #expect(shutdown.events.filter {
            $0.kind == "trigger" && !$0.detail.hasPrefix("none")
        }.map(\.detail) == ["imminent shutdownAnnounced"])
        let due = try #require(shutdown.events.first { $0.kind == "transitionDue" })
        #expect(due.detail.hasPrefix("shutdown") && due.at >= 30)
        let moved = shutdown.events.first { $0.kind == "evacuationMoved" }
        #expect((moved?.at ?? 99) < due.at)
        #expect(card(shutdown).contains { $0.contains("departing") })

        let sigterm = try await HydrangeaDrillNodeRunner.run(Library.load("runner-sigterm"))
        #expect(sigterm.passed, "\(failures(sigterm, .safety) + failures(sigterm, .liveness))")
        let crash = try #require(sigterm.events.first { $0.role == "subject" && $0.kind == "crash" })
        let moves = sigterm.events.filter { $0.kind == "evacuationMoved" }
        #expect(moves.count == 3 && moves.allSatisfy { $0.at < crash.at })
        // Exit after the grace period, not before it.
        let term = try #require(sigterm.events.first { $0.kind == "sigterm" })
        #expect(abs((crash.at - term.at) - 30) <= 1)

        let lies = try await HydrangeaDrillNodeRunner.run(Library.load("battery-lies"))
        #expect(lies.passed, "\(failures(lies, .safety) + failures(lies, .liveness))")
        #expect(lies.results(.liveness).allSatisfy { $0.outcome.isPass })
        // 12 % with 30 minutes left is Soon: the quiescent sessions move, the one mid-turn waits.
        #expect(lies.events.filter { $0.kind == "evacuationMoved" }.count == 2)
        #expect(lies.events.contains {
            $0.kind == "evacuationStranded" && $0.detail == "mid-turn-1: notQuiescent"
        })
    }
}
