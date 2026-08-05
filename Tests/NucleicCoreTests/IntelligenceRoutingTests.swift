import Foundation
import NucleicProtocol
import Testing

@testable import NucleicCore

/// Locks the Intelligence router's research-derived invariants: every purpose × level cell
/// resolves to a real, supported (model, effort) for every connected-provider combination;
/// cost never decreases as the slider rises; and the per-model rules hold for the whole
/// matrix (Opus 5 past `high` only on the two documented top cells, Fable only on the two
/// long-horizon Max cells, Haiku never off the light review/writing rows, `max` effort only
/// at the top of Planning/Debugging, `ultra` only for a Pro account at Max on Sol) — so a
/// future matrix edit can't silently reintroduce the misrouting failure modes the slider
/// exists to prevent. Where the current matrix takes a deliberate exception to a rule, the
/// exception is an explicit allowlist here rather than a loosened bound, so anything *else*
/// drifting the same way still fails.
@Suite struct IntelligenceRoutingTests {
    private let allLevels = IntelligenceLevel.allCases
    private let allPurposes = PromptPurpose.allCases
    private let fallback = (model: "claude-opus-5", effort: "high")
    private let routedLanes: [BackendID] = [.claudeCode, .codex, .grok]
    private let connectedCombos: [Set<BackendID>] = [
        [], [.claudeCode], [.codex], [.grok],
        [.claudeCode, .codex], [.claudeCode, .grok], [.codex, .grok],
        [.claudeCode, .codex, .grok],
    ]

    // MARK: Matrix shape

    @Test func everyCellCoversEveryLane() {
        for purpose in allPurposes {
            for level in allLevels {
                let cell = IntelligenceRouter.matrix[purpose]?[level]
                #expect(cell != nil, "missing cell \(purpose)/\(level)")
                let backends = Set((cell ?? []).compactMap { BackendID.forModel($0.sku) })
                #expect(
                    backends.isSuperset(of: Set(routedLanes)),
                    "\(purpose)/\(level) must offer a candidate on every routed lane")
            }
        }
    }

    /// In-session presentation follows matrix presence. Grok is a graded, first-class backend;
    /// only generic ACP wrappers remain auto-only.
    @Test func inSessionRoutingEligibilityMatchesMatrixLanes() {
        #expect(!EffortLadder.autoReasoningBackends.contains(.grok))
        for backend in routedLanes + [.codexExec] {
            #expect(
                IntelligenceRouter.supportsInSessionRouting(on: backend),
                "\(backend) should retain the Intelligence rail")
        }
        for backend in [
            BackendID.opencode, .openclaw, .hermes, .cursorAgent, .acp,
        ] {
            #expect(
                !IntelligenceRouter.supportsInSessionRouting(on: backend),
                "\(backend) has no Intelligence routing lane")
        }
    }

    /// Every lane resolves inside its own cell, so no single-provider user is pushed into a
    /// neighbouring level to find a model they can run.
    @Test func everyCellResolvesOnEveryLaneAtItsOwnLevel() {
        for purpose in allPurposes {
            for level in allLevels {
                for lane in routedLanes {
                    let resolution = IntelligenceRouter.route(
                        purpose: purpose, level: level, connected: [lane], fallback: fallback)
                    #expect(
                        BackendID.forModel(resolution.model) == lane,
                        "\(purpose)/\(level) left \(lane) without a route")
                    #expect(resolution.isAvailable)
                    #expect(
                        IntelligenceRouter.matrix[purpose]?[level]?
                            .contains(where: { $0.sku == resolution.model }) == true,
                        "\(purpose)/\(level) on \(lane) resolved out of a different cell")
                }
            }
        }
    }

    @Test func everyCandidateIsACatalogModelWithASupportedEffort() {
        for (purpose, row) in IntelligenceRouter.matrix {
            for (level, cell) in row {
                for candidate in cell {
                    let supported = EffortLadder.efforts(for: candidate.sku, codexPro: true)
                    #expect(
                        supported.contains(candidate.effort),
                        "\(purpose)/\(level): \(candidate.sku) doesn't support \(candidate.effort)")
                }
            }
        }
    }

    // MARK: Resolution invariants

    @Test func everyRouteResolvesToASupportedPair() {
        for purpose in allPurposes {
            for level in allLevels {
                for connected in connectedCombos {
                    for codexPro in [false, true] {
                        let r = IntelligenceRouter.route(
                            purpose: purpose, level: level, connected: connected,
                            codexPro: codexPro, fallback: fallback)
                        #expect(!r.model.isEmpty)
                        #expect(
                            EffortLadder.efforts(for: r.model, codexPro: codexPro)
                                .contains(r.effort),
                            "\(purpose)/\(level)/\(connected): \(r.model) · \(r.effort)")
                        if connected.isEmpty {
                            #expect(r.model == fallback.model, "nothing connected → default")
                        } else {
                            let backend = BackendID.forModel(r.model)
                            #expect(backend != nil && connected.contains(backend!))
                        }
                    }
                }
            }
        }
    }

    /// The slider's promise: moving right never gets *cheaper*. Checked per lane, since a
    /// single-provider user only ever sees one lane.
    @Test func costTierIsMonotonicInLevel() {
        for purpose in allPurposes {
            for lane in routedLanes.map({ Set<BackendID>([$0]) }) {
                var previous = -1
                for level in allLevels {
                    let r = IntelligenceRouter.route(
                        purpose: purpose, level: level, connected: lane, fallback: fallback)
                    let tier = IntelligenceRouter.costTier(of: r.model)
                    #expect(
                        tier >= previous,
                        "\(purpose) \(lane): tier dropped \(previous)→\(tier) at \(level)")
                    previous = tier
                }
            }
        }
    }

    // MARK: Research-derived per-model rules

    /// Opus stays at or below `high` — its measured peak band for routine work — everywhere
    /// except the top of the two rows that genuinely reward more thinking. Those two cells
    /// are named, so a third one can't appear without this test failing.
    @Test func opusExceedsHighOnlyOnTheDocumentedTopCells() {
        let allowed: [PromptPurpose: String] = [.debugging: "max", .review: "xhigh"]
        for (purpose, row) in IntelligenceRouter.matrix {
            for (level, cell) in row {
                for candidate in cell where candidate.sku.hasPrefix("claude-opus") {
                    if ["low", "medium", "high"].contains(candidate.effort) { continue }
                    #expect(
                        level == .max && allowed[purpose] == candidate.effort,
                        "\(purpose)/\(level): Opus past its measured peak (\(candidate.effort))")
                }
            }
        }
    }

    /// Fable is the long-horizon specialist and now appears on exactly two cells — the Max
    /// stop of the two rows whose whole point at that level is unbounded reasoning depth.
    @Test func fableOnlyOnThePlanningAndRefactorMaxCells() {
        let allowed: Set<PromptPurpose> = [.planning, .refactor]
        for (purpose, row) in IntelligenceRouter.matrix {
            for (level, cell) in row {
                for candidate in cell where candidate.sku.hasPrefix("claude-fable") {
                    #expect(
                        level == .max && allowed.contains(purpose),
                        "\(purpose)/\(level): Fable off its two specialist cells overpays")
                }
            }
        }
    }

    /// Haiku is currently unused by the matrix; this stays as a forward guard so a future
    /// edit can't put it anywhere it couldn't carry the work.
    @Test func haikuOnlyOnLightReviewAndWritingCells() {
        for (purpose, row) in IntelligenceRouter.matrix {
            for (level, cell) in row {
                for candidate in cell where candidate.sku.hasPrefix("claude-haiku") {
                    #expect(
                        [PromptPurpose.review, .writing].contains(purpose) && level <= .light,
                        "\(purpose)/\(level): Haiku can't carry implementation/planning work")
                }
            }
        }
    }

    /// `max` effort is the top of the ladder and stays at the top of the two rows that earn
    /// it: Planning (on the specialist) and Debugging (on Opus).
    @Test func maxEffortReservedForTheTopOfPlanningAndDebugging() {
        let allowed: [PromptPurpose: String] = [
            .planning: "claude-fable-5", .debugging: "claude-opus-5",
        ]
        for (purpose, row) in IntelligenceRouter.matrix {
            for (level, cell) in row {
                for candidate in cell where candidate.effort == "max" {
                    #expect(level == .max, "\(purpose)/\(level)")
                    #expect(
                        allowed[purpose] == candidate.sku,
                        "\(purpose)/\(level): \(candidate.sku) can't carry max effort")
                }
            }
        }
    }

    @Test func ultraOnlyForProAccountsAtMaxOnSol() {
        // Pro + Max on an ultra-eligible cell upgrades to Sol's `ultra`.
        let pro = IntelligenceRouter.route(
            purpose: .backendImpl, level: .max, connected: [.codex],
            codexPro: true, fallback: fallback)
        #expect(pro.model == "gpt-5.6-sol" && pro.effort == "ultra")
        // No Pro → stays xhigh; below Max → stays xhigh even for Pro.
        let free = IntelligenceRouter.route(
            purpose: .backendImpl, level: .max, connected: [.codex],
            codexPro: false, fallback: fallback)
        #expect(free.effort == "xhigh")
        let deep = IntelligenceRouter.route(
            purpose: .backendImpl, level: .deep, connected: [.codex],
            codexPro: true, fallback: fallback)
        #expect(deep.effort == "xhigh")
        // And never anywhere in the raw matrix.
        for (_, row) in IntelligenceRouter.matrix {
            for (_, cell) in row {
                #expect(cell.allSatisfy { $0.effort != EffortLadder.proEffort })
            }
        }
    }

    // MARK: Constraints

    // MARK: Competence

    /// The guarantee the whole competence signal exists to make: whatever quota, cost, pin, or
    /// incident pressure applies, the resolved model is never more than `marginalCompetenceBand`
    /// points off what the cell would have picked with no pressure at all. A route can be
    /// rebalanced; it can't be downgraded.
    @Test func noRouteLandsOutsideTheMarginalBand() {
        let pressures: [IntelligenceRouter.Limits] = [
            .init(),
            .init(providerUtilization: [.claudeCode: 99, .codex: 0]),
            .init(providerUtilization: [.claudeCode: 0, .codex: 99]),
            .init(providerUtilization: [.claudeCode: 50, .codex: 50]),
            .init(modelUtilization: ["claude-opus-5": 99, "claude-fable-5": 99]),
        ]
        for purpose in allPurposes {
            for level in allLevels {
                guard let cell = IntelligenceRouter.matrix[purpose]?[level],
                    let preferred = cell.first
                else {
                    Issue.record("missing cell \(purpose)/\(level)")
                    continue
                }
                for limits in pressures {
                    let r = IntelligenceRouter.route(
                        purpose: purpose, level: level,
                        connected: [.claudeCode, .codex, .grok], limits: limits,
                        fallback: fallback)
                    // A route that fell through to a *lower* cell (its whole level was
                    // quota-blocked) is the documented fallback path, not a band violation.
                    guard let competence = r.competence,
                        cell.contains(where: { $0.sku == r.model })
                    else { continue }
                    #expect(
                        abs(competence - preferred.competence)
                            <= IntelligenceRouter.marginalCompetenceBand,
                        """
                        \(purpose)/\(level) resolved to \(r.model) (\(competence)) vs preferred \
                        \(preferred.sku) (\(preferred.competence)) — outside the band
                        """)
                }
            }
        }
    }

    /// Competence is a within-cell judgement, so the *same* SKU is allowed to carry different
    /// numbers in different rows — but never two different numbers for the same (sku, effort)
    /// in the same cell, which would make the band ambiguous.
    @Test func competenceIsConsistentWithinEachCell() {
        for (purpose, row) in IntelligenceRouter.matrix {
            for (level, cell) in row {
                var byPair: [String: Int] = [:]
                for candidate in cell {
                    let key = "\(candidate.sku)|\(candidate.effort)"
                    if let existing = byPair[key] {
                        #expect(
                            existing == candidate.competence,
                            "\(purpose)/\(level): \(key) has two competence values")
                    }
                    byPair[key] = candidate.competence
                    #expect(
                        (0...100).contains(candidate.competence),
                        "\(purpose)/\(level): \(key) competence out of range")
                }
            }
        }
    }

    @Test func grokModelsExposeAGradedLadderAndACPWrappersDoNot() {
        for grok in ["grok-4.5", "grok-build"] {
            #expect(EffortLadder.efforts(for: grok) == ["low", "medium", "high"])
            #expect(EffortLadder.clampedEffort("xhigh", for: grok) == "high")
        }
        for wrapper in ["opencode", "openclaw", "hermes", "cursor-agent", "acp-agent"] {
            #expect(
                EffortLadder.efforts(for: wrapper) == ["auto"],
                "\(wrapper) should still expose only Auto")
        }
    }

    @Test func gpt56ExposesMaxIndependentOfProPlan() {
        for sku in ["gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna"] {
            #expect(EffortLadder.efforts(for: sku, codexPro: false).last == "max")
        }
        #expect(!EffortLadder.efforts(for: "gpt-5.5", codexPro: true).contains("max"))
        #expect(
            EffortLadder.efforts(for: "gpt-5.6-sol", codexPro: true)
                == ["low", "medium", "high", "xhigh", "max", "ultra"])
    }

    @Test func pinRestrictsToThePinnedProvider() {
        for purpose in allPurposes {
            for level in allLevels {
                let claude = IntelligenceRouter.route(
                    purpose: purpose, level: level, connected: [.claudeCode, .codex],
                    pinned: .claudeCode, fallback: fallback)
                #expect(BackendID.forModel(claude.model) == .claudeCode)
                let codex = IntelligenceRouter.route(
                    purpose: purpose, level: level, connected: [.claudeCode, .codex],
                    pinned: .codex, fallback: fallback)
                #expect(BackendID.forModel(codex.model) == .codex)
            }
        }
    }

    @Test func backendLockKeepsRoutingInsideTheSession() {
        // A locked backend counts as reachable even if the availability probe disagrees —
        // the session is already running on it.
        let r = IntelligenceRouter.route(
            purpose: .backendImpl, level: .balanced, connected: [.codex],
            backendLock: .claudeCode, fallback: fallback)
        #expect(BackendID.forModel(r.model) == .claudeCode)
        // `.codexExec` locks onto the Codex model lane.
        let exec = IntelligenceRouter.route(
            purpose: .frontendImpl, level: .balanced, connected: [],
            backendLock: .codexExec, fallback: fallback)
        #expect(BackendID.forModel(exec.model) == .codex)
    }

    @Test func degradedLaneIsDemotedNeverDropped() {
        // Balanced backend work prefers Sol; a Codex incident flips it to the Claude lane.
        let healthy = IntelligenceRouter.route(
            purpose: .backendImpl, level: .balanced, connected: [.claudeCode, .codex],
            fallback: fallback)
        #expect(healthy.model == "gpt-5.6-sol")
        let demoted = IntelligenceRouter.route(
            purpose: .backendImpl, level: .balanced, connected: [.claudeCode, .codex],
            degraded: [.codex], fallback: fallback)
        #expect(BackendID.forModel(demoted.model) == .claudeCode)
        // Everything degraded → the original ranking stands rather than resolving nothing.
        let allDown = IntelligenceRouter.route(
            purpose: .backendImpl, level: .balanced, connected: [.claudeCode, .codex],
            degraded: [.claudeCode, .codex], fallback: fallback)
        #expect(allDown.model == healthy.model)
    }

    @Test func reachedQuotaWindowsBecomeTemporaryRoutingLimits() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let future = now.addingTimeInterval(600)
        let claude = SubscriptionUsage(
            fiveHour: UsageWindow(utilization: 100, resetsAt: future),
            sevenDay: nil,
            sevenDayFable: UsageWindow(utilization: 100, resetsAt: future),
            sevenDayOpus: UsageWindow(utilization: 100, resetsAt: future),
            sevenDaySonnet: nil)
        let codex = CodexUsage(weekly: CodexUsageWindow(
            utilization: 100, windowMinutes: 10_080, resetsAt: future))
        let limits = IntelligenceRouter.Limits(
            claudeUsage: claude, codexUsage: codex,
            claudeRateLimit: nil, now: now)

        #expect(limits.providers == [.claudeCode, .codex])
        #expect(limits.models.contains("claude-opus-5"))
        #expect(limits.models.contains("claude-fable-5"))
        // The same stale snapshots stop excluding routes as soon as their reset passes.
        let reset = IntelligenceRouter.Limits(
            claudeUsage: claude, codexUsage: codex,
            claudeRateLimit: nil, now: future)
        #expect(reset.providers.isEmpty)
        #expect(reset.models.isEmpty)

        // With no OAuth snapshot, the Claude stream rejection is the coarse fallback.
        let coarse = IntelligenceRouter.Limits(
            claudeUsage: nil, codexUsage: nil,
            claudeRateLimit: RateLimit(status: "rejected", resetsAt: future), now: now)
        #expect(coarse.providers == [.claudeCode])
        let coarseReset = IntelligenceRouter.Limits(
            claudeUsage: nil, codexUsage: nil,
            claudeRateLimit: RateLimit(status: "rejected", resetsAt: future), now: future)
        #expect(coarseReset.providers.isEmpty)
    }

    @Test func exhaustedGrokCreditsLimitTheGrokLane() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let future = now.addingTimeInterval(600)
        // Included credits spent, and on-demand is off — the account is stopped either way.
        let spent = IntelligenceRouter.Limits(
            claudeUsage: nil, codexUsage: nil,
            grokUsage: GrokUsage(cycle: "monthly", utilization: 100, resetsAt: future),
            claudeRateLimit: nil, now: now)
        #expect(spent.providers == [.grok])
        #expect(spent.providerUtilization[.grok] == 100)
        // The same snapshot frees up once the billing period rolls over.
        let reset = IntelligenceRouter.Limits(
            claudeUsage: nil, codexUsage: nil,
            grokUsage: GrokUsage(cycle: "monthly", utilization: 100, resetsAt: future),
            claudeRateLimit: nil, now: future)
        #expect(reset.providers.isEmpty)
        #expect(reset.providerUtilization[.grok] == 0)
        // Room on the included allowance but the on-demand cap hit: still out of capacity.
        let overage = IntelligenceRouter.Limits(
            claudeUsage: nil, codexUsage: nil,
            grokUsage: GrokUsage(
                cycle: "monthly", utilization: 40, resetsAt: future,
                onDemandUsed: 20, onDemandCap: 20, onDemandEnabled: true),
            claudeRateLimit: nil, now: now)
        #expect(overage.providers == [.grok])
    }

    @Test func limitedPreferredProviderFallsThroughToOtherRankedLane() {
        let resolution = IntelligenceRouter.route(
            purpose: .backendImpl, level: .balanced,
            connected: [.claudeCode, .codex], limits: .init(providers: [.codex]),
            fallback: fallback)
        #expect(BackendID.forModel(resolution.model) == .claudeCode)
        #expect(resolution.isAvailable)
        #expect(resolution.reason.contains("usage limit"))
    }

    @Test func reachedFableWindowFallsThroughWithoutBlockingClaude() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let future = now.addingTimeInterval(600)
        let limits = IntelligenceRouter.Limits(
            claudeUsage: SubscriptionUsage(
                fiveHour: UsageWindow(utilization: 10, resetsAt: future),
                sevenDay: UsageWindow(utilization: 20, resetsAt: future),
                sevenDayFable: UsageWindow(utilization: 100, resetsAt: future),
                sevenDayOpus: nil, sevenDaySonnet: nil),
            codexUsage: nil, claudeRateLimit: nil, now: now)

        #expect(!limits.providers.contains(.claudeCode))
        #expect(limits.contains(model: "claude-fable-5"))
        #expect(!limits.contains(model: "claude-opus-5"))
        let resolution = IntelligenceRouter.route(
            purpose: .planning, level: .max,
            connected: [.claudeCode, .codex], limits: limits,
            fallback: fallback)
        #expect(resolution.model == "gpt-5.6-sol")
        #expect(resolution.reason.contains("usage limit"))
    }

    @Test func availableCapacityBreaksClosePerformanceCall() {
        // Sol and Opus are close choices for balanced backend work. With Codex's window
        // nearly consumed and ample Claude quota, preserve the scarce Codex capacity.
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 10, .codex: 90])
        let resolution = IntelligenceRouter.route(
            purpose: .backendImpl, level: .balanced,
            connected: [.claudeCode, .codex], limits: limits,
            fallback: fallback)

        #expect(resolution.model == "claude-opus-5")
        #expect(resolution.reason.contains("more available quota"))
    }

    @Test func liveUsageSnapshotsFeedAvailableCapacityScore() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        // Each window resets on its own schedule, well clear of its reset horizon — this test
        // is about the percentages reaching the score, and a window minutes from rolling over
        // deliberately reads as capacity the account already has (see the reset tests above).
        let session = now.addingTimeInterval(3 * 3600)
        let weekly = now.addingTimeInterval(5 * 86_400)
        let claude = SubscriptionUsage(
            fiveHour: UsageWindow(utilization: 10, resetsAt: session),
            sevenDay: UsageWindow(utilization: 5, resetsAt: weekly),
            sevenDayFable: UsageWindow(utilization: 80, resetsAt: weekly),
            sevenDayOpus: UsageWindow(utilization: 15, resetsAt: weekly),
            sevenDaySonnet: nil)
        let codex = CodexUsage(weekly: CodexUsageWindow(
            utilization: 90, windowMinutes: 10_080, resetsAt: weekly))
        let limits = IntelligenceRouter.Limits(
            claudeUsage: claude, codexUsage: codex,
            claudeRateLimit: nil, now: now)

        let resolution = IntelligenceRouter.route(
            purpose: .backendImpl, level: .balanced,
            connected: [.claudeCode, .codex], limits: limits,
            fallback: fallback)
        #expect(resolution.model == "claude-opus-5")
        #expect(limits.modelUtilization["claude-fable-5"] == 80)
    }

    /// Balancing is live at any utilization for an in-band pair — it is not gated behind a
    /// "nearly exhausted" threshold. Sol (91) and Opus at medium (88) are 3 points apart, so
    /// a plain 40/60 split is enough to move the route to the cooler provider.
    @Test func inBandPairsBalanceEvenAtModerateUtilization() {
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 40, .codex: 60])
        let resolution = IntelligenceRouter.route(
            purpose: .backendImpl, level: .balanced,
            connected: [.claudeCode, .codex], limits: limits,
            fallback: fallback)

        #expect(resolution.model == "claude-opus-5")
        #expect(resolution.reason.contains("more available quota"))
    }

    /// A window nearly consumed but minutes from rolling over is not scarce — it is capacity
    /// the account is about to be handed back. Percent-remaining alone reads it backwards and
    /// sheds work off the lane that is about to refill.
    @Test func imminentResetCreditsTheLaneAboutToRefill() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func limits(resetIn seconds: TimeInterval) -> IntelligenceRouter.Limits {
            IntelligenceRouter.Limits(
                providerUtilization: [.claudeCode: 90, .codex: 60],
                providerResets: [.claudeCode: .init(
                    resetsAt: now.addingTimeInterval(seconds), windowLength: 5 * 3600)],
                asOf: now)
        }
        // Four hours out on a five-hour window isn't "soon": the raw percentages stand, and
        // the route stays on the lane that actually has more left.
        let distant = IntelligenceRouter.route(
            purpose: .backendImpl, level: .balanced,
            connected: [.claudeCode, .codex], limits: limits(resetIn: 4 * 3600),
            fallback: fallback)
        #expect(distant.model == "gpt-5.6-sol")

        // Five minutes out, the same 90% window is about to come back in full.
        let imminent = IntelligenceRouter.route(
            purpose: .backendImpl, level: .balanced,
            connected: [.claudeCode, .codex], limits: limits(resetIn: 300),
            fallback: fallback)
        #expect(imminent.model == "claude-opus-5")
        // And the note names the reading that flipped it rather than claiming the lane it
        // chose has more quota, which the percentages plainly contradict.
        #expect(imminent.reason.contains("quota window resets shortly"))
        #expect(!imminent.reason.contains("more available quota"))
    }

    /// Proximity is judged as a fraction of the window, so "about to reset" means the same
    /// thing on a 5-hour window and a weekly one.
    @Test func resetProximityScalesWithTheWindowLength() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func capacity(windowLength: TimeInterval) -> Double {
            IntelligenceRouter.Limits(
                providerUtilization: [.claudeCode: 90],
                providerResets: [.claudeCode: .init(
                    resetsAt: now.addingTimeInterval(3 * 3600), windowLength: windowLength)],
                asOf: now
            ).effectiveCapacity(forModel: "claude-opus-5")
        }
        // Three hours before a 5-hour window rolls over you are two hours *into* it — not
        // close to the end at all, so the 90% reading stands.
        #expect(capacity(windowLength: 5 * 3600) == 0.1)
        // The same three hours is the tail of a weekly window, whose horizon is ~17h wide.
        #expect(capacity(windowLength: 7 * 86_400) > 0.9)
    }

    /// The credit eases in rather than snapping on, so a route can't chatter as a reset comes
    /// into view: zero at the horizon, non-decreasing inside it, whole window back at the reset.
    @Test func resetCreditIsContinuousAndMonotonicAcrossTheHorizon() {
        let resetsAt = Date(timeIntervalSince1970: 2_000_000)
        let window: TimeInterval = 5 * 3600
        let horizon = window * IntelligenceRouter.Limits.resetHorizonFraction
        func capacity(secondsBeforeReset: TimeInterval) -> Double {
            IntelligenceRouter.Limits(
                providerUtilization: [.claudeCode: 80],
                providerResets: [.claudeCode: .init(resetsAt: resetsAt, windowLength: window)],
                asOf: resetsAt.addingTimeInterval(-secondsBeforeReset)
            ).effectiveCapacity(forModel: "claude-opus-5")
        }
        let raw = 0.20
        // Outside the horizon, and exactly on it, the reading is the raw percentage.
        #expect(capacity(secondsBeforeReset: horizon * 3) == raw)
        #expect(abs(capacity(secondsBeforeReset: horizon) - raw) < 0.000_001)
        // Just inside, the credit is still ~0 — smoothstep starts flat, so there is no step.
        #expect(abs(capacity(secondsBeforeReset: horizon - 1) - raw) < 0.001)
        // At the reset the whole window reads as free.
        #expect(abs(capacity(secondsBeforeReset: 0) - 1) < 0.000_001)
        let samples = stride(from: horizon, through: 0, by: -horizon / 20)
            .map { capacity(secondsBeforeReset: $0) }
        #expect(zip(samples, samples.dropFirst()).allSatisfy { $0 <= $1 + 0.000_001 })
    }

    /// 30% left on Claude Max 20x is far more compute than 30% left on ChatGPT Plus. With both
    /// plans known, the comparison is of absolute headroom rather than of percentages.
    @Test func knownPlansCompareAbsoluteHeadroomNotPercentages() {
        func route(
            claude: Double, codex: Double, plans: [BackendID: Double]
        ) -> IntelligenceRouter.Resolution {
            IntelligenceRouter.route(
                purpose: .backendImpl, level: .balanced,
                connected: [.claudeCode, .codex],
                limits: .init(
                    providerUtilization: [.claudeCode: claude, .codex: codex],
                    planWeights: plans),
                fallback: fallback)
        }
        let maxVsPlus: [BackendID: Double] = [.claudeCode: 6, .codex: 2]

        // Both lanes untouched: identical percentages, but not identical amounts of work left.
        #expect(route(claude: 0, codex: 0, plans: [:]).model == "gpt-5.6-sol")
        let weighted = route(claude: 0, codex: 0, plans: maxVsPlus)
        #expect(weighted.model == "claude-opus-5")
        #expect(weighted.reason.contains("more absolute headroom on this plan"))

        // The bigger plan doesn't win on being bigger once it has actually been spent.
        #expect(route(claude: 80, codex: 0, plans: maxVsPlus).model == "gpt-5.6-sol")
    }

    /// A lane whose plan we can't size — team/enterprise pooling, a tier we don't recognize,
    /// or nothing fetched yet — is never penalized for the missing telemetry.
    @Test func unknownPlansLeaveTheDecisionExactlyAsItWas() {
        func route(plans: [BackendID: Double]) -> String {
            IntelligenceRouter.route(
                purpose: .backendImpl, level: .balanced,
                connected: [.claudeCode, .codex],
                limits: .init(
                    providerUtilization: [.claudeCode: 40, .codex: 60], planWeights: plans),
                fallback: fallback
            ).model
        }
        let baseline = route(plans: [:])
        // One side known is nothing to compare against, so it stays the identity.
        #expect(route(plans: [.claudeCode: 6]) == baseline)
        #expect(route(plans: [.codex: 2]) == baseline)
        // A zero/negative weight is treated as unknown rather than as an empty plan.
        #expect(route(plans: [.claudeCode: 6, .codex: 0]) == baseline)
    }

    /// A third lane with no plan of its own sits between the ones we do know, rather than
    /// above them (which treating it as full-size would do) or below.
    @Test func unpricedLaneSitsBetweenTheKnownPlans() {
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 0, .codex: 0, .grok: 0],
            planWeights: [.claudeCode: 6, .codex: 2])
        let claude = limits.effectiveCapacity(forModel: "claude-opus-5")
        let codex = limits.effectiveCapacity(forModel: "gpt-5.6-sol")
        let grok = limits.effectiveCapacity(forModel: "grok-4.5")
        #expect(codex < grok && grok < claude)
    }

    /// A full window is full: neither an imminent reset nor a generous plan un-blocks it.
    /// What they do buy is a better explanation — how long the block actually lasts.
    @Test func exhaustedLanesStayExcludedButSayWhenTheyReturn() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let claude = SubscriptionUsage(
            fiveHour: UsageWindow(utilization: 100, resetsAt: now.addingTimeInterval(8_040)),
            sevenDay: nil, sevenDayFable: nil, sevenDayOpus: nil, sevenDaySonnet: nil)
        let codex = CodexUsage(
            weekly: CodexUsageWindow(
                utilization: 100, windowMinutes: 10_080,
                resetsAt: now.addingTimeInterval(3 * 86_400)),
            planType: "pro")
        let limits = IntelligenceRouter.Limits(
            claudeUsage: claude, codexUsage: codex, claudeRateLimit: nil, now: now,
            claudePlan: .claude("default_claude_max_20x"), codexPlan: .codex("pro"))

        #expect(limits.providers == [.claudeCode, .codex])
        #expect(limits.contains(model: "gpt-5.6-sol"))
        let resolution = IntelligenceRouter.route(
            purpose: .backendImpl, level: .balanced,
            connected: [.claudeCode, .codex], limits: limits, fallback: fallback)
        #expect(!resolution.isAvailable)
        // The Claude session window is the first one back, 2h14m out.
        #expect(resolution.reason.contains("the first frees up in 2h 14m"))
    }

    /// The live snapshot path records each window's *own* reset, and for Claude specifically
    /// the reset of whichever window is currently binding — crediting the weekly window's
    /// distant rollover against a nearly-full session window would read the posture backwards.
    @Test func liveSnapshotsCarryTheBindingWindowsReset() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let sessionReset = now.addingTimeInterval(600)
        let weeklyReset = now.addingTimeInterval(5 * 86_400)
        let limits = IntelligenceRouter.Limits(
            claudeUsage: SubscriptionUsage(
                fiveHour: UsageWindow(utilization: 95, resetsAt: sessionReset),
                sevenDay: UsageWindow(utilization: 30, resetsAt: weeklyReset),
                sevenDayFable: nil,
                sevenDayOpus: UsageWindow(utilization: 40, resetsAt: weeklyReset),
                sevenDaySonnet: nil),
            codexUsage: CodexUsage(weekly: CodexUsageWindow(
                utilization: 50, windowMinutes: 10_080, resetsAt: weeklyReset)),
            claudeRateLimit: nil, now: now,
            claudePlan: .claude("default_claude_max_20x"), codexPlan: .codex("plus"))

        // 95% beats 30%, so the session window binds and its reset is the one recorded.
        #expect(limits.providerUtilization[.claudeCode] == 95)
        #expect(limits.providerResets[.claudeCode]?.resetsAt == sessionReset)
        #expect(limits.modelResets["claude-opus-5"]?.resetsAt == weeklyReset)
        #expect(limits.planWeights[.claudeCode] == 6)
        #expect(limits.planWeights[.codex] == 2)
        // Ten minutes from that reset, the lane reads as nearly free again — but the 40% Opus
        // family window resets days out, so it still caps what the family is worth.
        let opus = limits.capacityBreakdown(forModel: "claude-opus-5")
        #expect(opus.raw == 0.05)
        #expect(abs(opus.credited - 0.6) < 0.000_001)
    }

    /// The other half of the cost/benefit rule: a *significant* competence gap keeps the
    /// preferred model no matter how lopsided the quota picture is. Balanced writing ranks
    /// Opus at 88 against Terra at 79 and Grok at 80 — both far outside the band — so a Claude
    /// account at 99% still routes to Opus rather than downgrading the work.
    @Test func significantCompetenceGapResistsEvenExtremeQuotaPressure() {
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 99, .codex: 0])
        let resolution = IntelligenceRouter.route(
            purpose: .writing, level: .balanced,
            connected: [.claudeCode, .codex, .grok], limits: limits,
            fallback: fallback)

        #expect(resolution.model == "claude-opus-5")
        #expect(resolution.competence == 88)
        #expect(!resolution.reason.contains("more available quota"))
    }

    /// The specialist cells are no exception once the gap is genuinely marginal: Fable at 98
    /// and Sol at 94 sit exactly on the band edge, so a nearly-exhausted Claude window is a
    /// real reason to take the equivalent route on the idle provider. Grok, 15 points back,
    /// is never in that conversation.
    @Test func marginalSpecialistGapYieldsToAnExhaustedProvider() {
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 95, .codex: 0])
        let resolution = IntelligenceRouter.route(
            purpose: .planning, level: .max,
            connected: [.claudeCode, .codex, .grok], limits: limits,
            fallback: fallback)

        #expect(resolution.model == "gpt-5.6-sol")
        #expect(resolution.reason.contains("more available quota"))

        // With both providers fresh, the specialist cell still holds its rank.
        let rested = IntelligenceRouter.route(
            purpose: .planning, level: .max,
            connected: [.claudeCode, .codex, .grok],
            limits: .init(providerUtilization: [.claudeCode: 0, .codex: 0]),
            fallback: fallback)
        #expect(rested.model == "claude-fable-5")
    }

    @Test func familyCapacityContributesToModelWorthwhileScore() {
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 10, .codex: 20],
            modelUtilization: ["claude-opus-5": 95])
        #expect(
            abs((limits.availableCapacity(forModel: "claude-opus-5") ?? -1) - 0.05)
                < 0.000_001)
        #expect(
            abs((limits.availableCapacity(forModel: "claude-sonnet-5") ?? -1) - 0.9)
                < 0.000_001)
        #expect(
            abs((limits.availableCapacity(forModel: "gpt-5.6-sol") ?? -1) - 0.8)
                < 0.000_001)
    }

    @Test func quotaTemporarilyOverridesProviderPin() {
        let resolution = IntelligenceRouter.route(
            purpose: .planning, level: .balanced,
            connected: [.claudeCode, .codex], pinned: .claudeCode,
            limits: .init(providers: [.claudeCode]), fallback: fallback)
        #expect(BackendID.forModel(resolution.model) == .codex)
        #expect(resolution.reason.contains("pinned provider"))
    }

    @Test func modelFamilyLimitUsesNearestSamePurposeMatch() {
        let resolution = IntelligenceRouter.route(
            purpose: .planning, level: .balanced,
            connected: [.claudeCode], pinned: .claudeCode,
            limits: .init(models: ["claude-opus-5"]), fallback: fallback)
        #expect(resolution.model == "claude-sonnet-5")
        #expect(resolution.isAvailable)
        #expect(resolution.reason.contains("nearest available match"))
    }

    @Test func fullyLimitedLockedBackendIsUnavailable() {
        let resolution = IntelligenceRouter.route(
            purpose: .debugging, level: .deep,
            connected: [.claudeCode, .codex], backendLock: .claudeCode,
            limits: .init(providers: [.claudeCode]), fallback: fallback)
        #expect(!resolution.isAvailable)
        #expect(resolution.reason.contains("every compatible model"))
    }

    // MARK: Mixed-intent blend

    /// Light is the stop where Writing and Debugging still sit a tier apart on the Claude
    /// lane (Balanced puts both on the same tier, so it exercises the no-raise branch).
    @Test func mixedIntentRaisesPrimaryToSecondaryCostFloor() {
        let primary = IntelligenceRouter.route(
            purpose: .writing, level: .light, connected: [.claudeCode],
            fallback: fallback)
        let secondary = IntelligenceRouter.route(
            purpose: .debugging, level: .light, connected: [.claudeCode],
            fallback: fallback)
        let mixed = IntelligenceRouter.routeMixed(
            primary: .writing, secondary: .debugging, level: .light,
            connected: [.claudeCode], fallback: fallback)

        #expect(IntelligenceRouter.costTier(of: primary.model) == 1)
        #expect(IntelligenceRouter.costTier(of: secondary.model) == 2)
        #expect(IntelligenceRouter.costTier(of: mixed.model) == 2)
        #expect(mixed.purpose == .writing)
        #expect(mixed.level == .light)
        #expect(mixed.reason.contains("\(PromptPurpose.writing.displayName) + \(PromptPurpose.debugging.displayName)"))
        #expect(mixed.reason.contains("secondary intent's cost tier"))
    }

    @Test func mixedIntentBlendStaysBoundedForEveryPair() {
        for primaryPurpose in allPurposes {
            for secondaryPurpose in allPurposes where secondaryPurpose != primaryPurpose {
                for level in allLevels {
                    for connected in connectedCombos.dropFirst() {
                        let primary = IntelligenceRouter.route(
                            purpose: primaryPurpose, level: level, connected: connected,
                            fallback: fallback)
                        let secondary = IntelligenceRouter.route(
                            purpose: secondaryPurpose, level: level, connected: connected,
                            fallback: fallback)
                        let mixed = IntelligenceRouter.routeMixed(
                            primary: primaryPurpose, secondary: secondaryPurpose,
                            level: level, connected: connected, fallback: fallback)
                        let primaryTier = IntelligenceRouter.costTier(of: primary.model)
                        let secondaryTier = IntelligenceRouter.costTier(of: secondary.model)
                        let mixedTier = IntelligenceRouter.costTier(of: mixed.model)
                        #expect(
                            mixedTier >= max(primaryTier, secondaryTier),
                            "\(primaryPurpose)+\(secondaryPurpose) at \(level) under-routes")
                        #expect(
                            mixedTier <= max(primaryTier, secondaryTier) + 1,
                            "\(primaryPurpose)+\(secondaryPurpose) at \(level) over-routes")
                        #expect(mixed.purpose == primaryPurpose)
                        #expect(mixed.level == level)
                    }
                }
            }
        }
    }

    // MARK: Misroute damage bound

    /// Purpose pairs allowed to drift two tiers instead of one. `quickFix` is now capped at
    /// the mid tier at *every* level — deliberately, so a "quick fix" can never turn into a
    /// scope-expanding refactor — while Debugging and Refactor climb to the top of their
    /// rows. That makes a quickFix↔heavy misclassification a two-tier move by construction.
    /// It is an allowlist rather than a loosened bound so every other pair still gets the
    /// one-tier guarantee.
    private let twoTierDriftPairs: [Set<PromptPurpose>] = [
        [.quickFix, .debugging],
        [.quickFix, .refactor],
    ]

    /// The binding accuracy invariant: even when the heuristic classifier mislabels a
    /// fixture, routing its *predicted* purpose lands within one cost tier of routing the
    /// *true* purpose (two for the documented pairs above), at every level and in every
    /// lane — so a misclassification can never cause the 12× overpay (or a hard task on a
    /// toy model) the feature exists to prevent.
    @Test func fixtureMisroutesStayWithinOneCostTier() throws {
        for fixture in try PurposeFixtures.load() {
            let predicted = HeuristicPurposeClassifier.classify(fixture.prompt).purpose
            guard let truth = PromptPurpose(rawValue: fixture.purpose) else {
                Issue.record("unknown label \(fixture.purpose)")
                continue
            }
            for level in allLevels {
                for connected in connectedCombos.dropFirst() {  // skip the empty set
                    let routedPredicted = IntelligenceRouter.route(
                        purpose: predicted, level: level, connected: connected,
                        fallback: fallback)
                    let routedTruth = IntelligenceRouter.route(
                        purpose: truth, level: level, connected: connected, fallback: fallback)
                    let drift = abs(
                        IntelligenceRouter.costTier(of: routedPredicted.model)
                            - IntelligenceRouter.costTier(of: routedTruth.model))
                    let bound = twoTierDriftPairs.contains([predicted, truth]) ? 2 : 1
                    #expect(
                        drift <= bound,
                        """
                        "\(fixture.prompt)": predicted \(predicted) vs true \(truth) drifts \
                        \(drift) tiers at \(level) with \(connected) (bound \(bound))
                        """)
                }
            }
        }
    }
}

/// The labeled prompt set shared by the routing and classifier suites.
enum PurposeFixtures {
    struct Fixture: Decodable {
        let prompt: String
        let purpose: String
    }

    static func load() throws -> [Fixture] {
        guard
            let url = Bundle.module.url(
                forResource: "purpose-prompts", withExtension: "json", subdirectory: "Fixtures")
        else {
            fatalError("missing fixture purpose-prompts.json")
        }
        return try JSONDecoder().decode([Fixture].self, from: Data(contentsOf: url))
    }
}
