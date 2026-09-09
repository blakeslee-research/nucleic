import Foundation
import NucleicProtocol
import Testing

@testable import NucleicCore

/// Locks the Intelligence router's research-derived invariants: every purpose × level cell
/// resolves to a real, supported (model, effort) for every connected-provider combination;
/// cost never decreases as the slider rises; and the per-model rules hold for the whole
/// matrix (Opus 5 past `high` only on the two documented top cells, Fable only on the two
/// long-horizon Max cells, Haiku never off the light review/writing rows, `max` effort only
/// at the top of Planning/Debugging or on cheap-tier Luna, `ultra` only for a Pro account at
/// Max on Sol) — so a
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
        let allowed: [PromptPurpose: String] = [
            .debugging: "max", .review: "xhigh", .adversarialReview: "max",
        ]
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

    /// `max` effort is the top of the ladder and stays at the top of the three rows that earn
    /// it: Planning (on the specialist), and Debugging and Adversarial review (on Opus) — the
    /// two rows whose top stop is spent looking for something that is hiding.
    ///
    /// Luna is the standing exception, and the only SKU exempted here: on every other model
    /// `max` is a splurge, while on Luna it is the sole rung where the model is competitive at
    /// all — and it still lands a cost tier *below* the mid-tier models it replaced. Guarding
    /// by SKU rather than dropping the rule keeps the splurge check live for everything else.
    @Test func maxEffortReservedForTheTopOfTheRowsThatEarnIt() {
        let allowed: [PromptPurpose: String] = [
            .planning: "claude-fable-5-1", .debugging: "claude-opus-5",
            .adversarialReview: "claude-opus-5",
        ]
        for (purpose, row) in IntelligenceRouter.matrix {
            for (level, cell) in row {
                for candidate in cell where candidate.effort == "max" {
                    if candidate.sku == "gpt-5.6-luna" {
                        #expect(
                            IntelligenceRouter.costTier(of: candidate.sku) == 0,
                            "Luna's max-effort exemption is priced on it staying the cheap tier")
                        continue
                    }
                    #expect(level == .max, "\(purpose)/\(level)")
                    #expect(
                        allowed[purpose] == candidate.sku,
                        "\(purpose)/\(level): \(candidate.sku) can't carry max effort")
                }
            }
        }
    }

    /// The swap this change exists to make: outside `frontendImpl`, Sonnet is never what a
    /// multi-provider account routes to — Luna at `max` measures above it and costs a tier
    /// less. Sonnet stays *in* those cells as the Claude lane, which the next test pins.
    @Test func sonnetIsNotRoutedOutsideTheFrontendRow() {
        for purpose in allPurposes where purpose != .frontendImpl {
            for level in allLevels {
                let r = IntelligenceRouter.route(
                    purpose: purpose, level: level,
                    connected: [.claudeCode, .codex, .grok], fallback: fallback)
                #expect(
                    !r.model.hasPrefix("claude-sonnet"),
                    "\(purpose)/\(level) still routes to \(r.model)")
            }
        }
    }

    /// …and a Claude-only account still gets Sonnet on exactly the cells it used to, at its own
    /// level. Luna replacing Sonnet as the *route* must not cost the Claude lane its coverage.
    @Test func claudeOnlyAccountsKeepSonnetOnTheLightStops() {
        for purpose in allPurposes {
            for level in allLevels {
                let claudeCandidates = (IntelligenceRouter.matrix[purpose]?[level] ?? [])
                    .filter { BackendID.forModel($0.sku) == .claudeCode }
                #expect(
                    claudeCandidates.count == 1,
                    "\(purpose)/\(level) offers \(claudeCandidates.count) Claude candidates")
                let r = IntelligenceRouter.route(
                    purpose: purpose, level: level, connected: [.claudeCode],
                    fallback: fallback)
                #expect(r.model == claudeCandidates.first?.sku)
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
        let now = Date(timeIntervalSince1970: 1_000_000)
        let window: TimeInterval = 10_000
        let halfway = IntelligenceRouter.Limits.ResetHorizon(
            resetsAt: now.addingTimeInterval(window * 0.5), windowLength: window)
        let pressures: [IntelligenceRouter.Limits] = [
            .init(),
            .init(
                providerUtilization: [.claudeCode: 99, .codex: 0],
                providerResets: [.claudeCode: halfway, .codex: halfway], asOf: now),
            .init(
                providerUtilization: [.claudeCode: 0, .codex: 99],
                providerResets: [.claudeCode: halfway, .codex: halfway], asOf: now),
            .init(
                providerUtilization: [.claudeCode: 60, .codex: 60],
                providerResets: [.claudeCode: halfway, .codex: halfway], asOf: now),
            .init(
                modelUtilization: ["claude-opus-5": 99, "claude-fable-5-1": 99],
                modelResets: ["claude-opus-5": halfway, "claude-fable-5-1": halfway],
                asOf: now),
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

    /// GPT-6 Astra is deliberately *unrouted*: it is reachable only by typing `/override:`, so it
    /// must appear in no matrix cell and never come back from a resolution, on any lane, at any
    /// level — while still carrying a correct ladder for the chat a directive starts on it.
    @Test func gpt6AstraCarriesMaxYetIsUnroutable() {
        #expect(EffortLadder.supportsMaxEffort("gpt-6-astra"))
        #expect(EffortLadder.efforts(for: "gpt-6-astra", codexPro: false).last == "max")
        // `ultra` stays Sol's alone, Pro plan or not.
        #expect(!EffortLadder.efforts(for: "gpt-6-astra", codexPro: true).contains("ultra"))

        for purpose in allPurposes {
            for level in allLevels {
                let cell = IntelligenceRouter.matrix[purpose]?[level] ?? []
                #expect(
                    !cell.contains { $0.sku == "gpt-6-astra" },
                    "\(purpose)/\(level) must not offer the override-only SKU")
                for connected in connectedCombos {
                    for pinned in [nil] + routedLanes.map(Optional.init) {
                        let route = IntelligenceRouter.route(
                            purpose: purpose, level: level, connected: connected,
                            pinned: pinned, fallback: fallback)
                        #expect(route.model != "gpt-6-astra")
                    }
                }
            }
        }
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

    // MARK: Adversarial review

    /// The row's reason for existing: an explicitly adversarial pass gets the strongest
    /// analytical model on whatever lane the account has, at *every* stop — a model that can't
    /// see the flaw doesn't return a cheaper review, it returns "looks fine". The slider then
    /// buys reasoning depth on that model, so effort never falls as it rises either.
    @Test func adversarialReviewHoldsTheTopAnalyticalModelAtEveryStop() {
        let strongest: [BackendID: String] = [
            .claudeCode: "claude-opus-5", .codex: "gpt-5.6-sol", .grok: "grok-4.5",
        ]
        for lane in routedLanes {
            var previousEffort = -1
            for level in allLevels {
                let r = IntelligenceRouter.route(
                    purpose: .adversarialReview, level: level, connected: [lane],
                    fallback: fallback)
                #expect(r.model == strongest[lane], "\(lane)/\(level) resolved \(r.model)")
                let rung = EffortLadder.efforts.firstIndex(of: r.effort) ?? -1
                #expect(rung >= previousEffort, "\(lane): effort dropped at \(level)")
                previousEffort = rung
            }
        }
    }

    /// It can never route *under* the ordinary review row it splits off from — at any stop, on
    /// any connected set. That's the bound that makes the split safe: the worst case of reading
    /// a plain review as adversarial is an overpay, never a weaker model on harder work.
    @Test func adversarialReviewNeverRoutesUnderOrdinaryReview() {
        for level in allLevels {
            for connected in connectedCombos.dropFirst() {
                let review = IntelligenceRouter.route(
                    purpose: .review, level: level, connected: connected, fallback: fallback)
                let adversarial = IntelligenceRouter.route(
                    purpose: .adversarialReview, level: level, connected: connected,
                    fallback: fallback)
                #expect(
                    IntelligenceRouter.costTier(of: adversarial.model)
                        >= IntelligenceRouter.costTier(of: review.model),
                    "\(level)/\(connected): \(adversarial.model) routes under \(review.model)")
            }
        }
    }

    /// At the top stop the row spends the top of the ladder too — Opus at `max`, and Sol's
    /// Pro-only `ultra` for an account that has it.
    @Test func adversarialReviewTopStopReachesTheTopOfTheLadder() {
        let claude = IntelligenceRouter.route(
            purpose: .adversarialReview, level: .max, connected: [.claudeCode],
            fallback: fallback)
        #expect(claude.model == "claude-opus-5" && claude.effort == "max")
        let pro = IntelligenceRouter.route(
            purpose: .adversarialReview, level: .max, connected: [.codex],
            codexPro: true, fallback: fallback)
        #expect(pro.model == "gpt-5.6-sol" && pro.effort == "ultra")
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
        #expect(limits.models.contains("claude-fable-5-1"))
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
        #expect(limits.contains(model: "claude-fable-5-1"))
        #expect(!limits.contains(model: "claude-opus-5"))
        let resolution = IntelligenceRouter.route(
            purpose: .planning, level: .max,
            connected: [.claudeCode, .codex], limits: limits,
            fallback: fallback)
        #expect(resolution.model == "gpt-5.6-sol")
        #expect(resolution.reason.contains("usage limit"))
    }

    /// A high utilization percentage by itself says nothing about pressure: without the
    /// period's length, reset, and snapshot time there is no rate to compare with quota.
    @Test func utilizationAloneDoesNotCreateQuotaPressure() {
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 0, .codex: 90])
        let resolution = IntelligenceRouter.route(
            purpose: .backendImpl, level: .balanced,
            connected: [.claudeCode, .codex], limits: limits,
            fallback: fallback)

        #expect(limits.pacingScore(forModel: "gpt-5.6-sol") == 1)
        #expect(resolution.model == "gpt-5.6-sol")
    }

    @Test func planSizeMetadataDoesNotCreateQuotaPressure() {
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 0, .codex: 0],
            planWeights: [.claudeCode: 6, .codex: 2])
        let resolution = IntelligenceRouter.route(
            purpose: .backendImpl, level: .balanced,
            connected: [.claudeCode, .codex], limits: limits,
            fallback: fallback)

        #expect(limits.planWeights[.claudeCode] == 6)
        #expect(resolution.model == "gpt-5.6-sol")
    }

    /// The sustainable rate is one percentage point of quota per percentage point of elapsed
    /// time. 50% consumed at 40% elapsed is projected to run out early, so an interchangeable
    /// model on an on-pace provider takes the work.
    @Test func usageAheadOfElapsedPeriodCreatesQuotaPressure() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let window: TimeInterval = 10_000
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 10, .codex: 50],
            providerResets: [
                .claudeCode: .init(
                    resetsAt: now.addingTimeInterval(window * 0.8), windowLength: window),
                .codex: .init(
                    resetsAt: now.addingTimeInterval(window * 0.6), windowLength: window),
            ],
            asOf: now)
        let resolution = IntelligenceRouter.route(
            purpose: .backendImpl, level: .balanced,
            connected: [.claudeCode, .codex], limits: limits,
            fallback: fallback)

        #expect(abs(limits.pacingScore(forModel: "gpt-5.6-sol") - 0.8) < 0.000_001)
        #expect(limits.pacingScore(forModel: "claude-opus-5") == 1)
        #expect(resolution.model == "claude-opus-5")
        #expect(resolution.reason.contains("using quota faster than its period is passing"))
    }

    @Test func liveUsageSnapshotsFeedQuotaPaceScore() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        // The Codex week is only ~29% elapsed but 90% consumed, while Claude's session is 40%
        // elapsed and 10% consumed. The live reset metadata makes that rate visible to routing.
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
        #expect(limits.modelUtilization["claude-fable-5-1"] == 80)
    }

    /// Equal-to or below elapsed time is sustainable and therefore neutral. A raw 40/60 split
    /// must not move an in-band route when both providers are on pace.
    @Test func onPaceProvidersDoNotRebalanceOnRawUtilization() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let window: TimeInterval = 10_000
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 40, .codex: 60],
            providerResets: [
                .claudeCode: .init(
                    resetsAt: now.addingTimeInterval(window * 0.5), windowLength: window),
                .codex: .init(
                    resetsAt: now.addingTimeInterval(window * 0.4), windowLength: window),
            ],
            asOf: now)
        let resolution = IntelligenceRouter.route(
            purpose: .backendImpl, level: .balanced,
            connected: [.claudeCode, .codex], limits: limits,
            fallback: fallback)

        #expect(abs(limits.pacingScore(forModel: "claude-opus-5") - 1) < 0.000_001)
        #expect(abs(limits.pacingScore(forModel: "gpt-5.6-sol") - 1) < 0.000_001)
        #expect(resolution.model == "gpt-5.6-sol")
    }

    /// When both providers are under pressure, compare their normalized pace multipliers. A
    /// provider at 80% usage / 70% elapsed (1.14× pace) is healthier than one at 60% / 40%
    /// (1.5×), even though the healthier provider has less raw percentage remaining.
    @Test func multiplePressuredProvidersCompareByNormalizedPace() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let window: TimeInterval = 10_000
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 80, .codex: 60],
            providerResets: [
                .claudeCode: .init(
                    resetsAt: now.addingTimeInterval(window * 0.3), windowLength: window),
                .codex: .init(
                    resetsAt: now.addingTimeInterval(window * 0.6), windowLength: window),
            ],
            asOf: now)
        let resolution = IntelligenceRouter.route(
            purpose: .backendImpl, level: .balanced,
            connected: [.claudeCode, .codex], limits: limits,
            fallback: fallback)

        #expect(abs(limits.pacingScore(forModel: "claude-opus-5") - 0.875) < 0.000_001)
        #expect(abs(limits.pacingScore(forModel: "gpt-5.6-sol") - (2.0 / 3.0)) < 0.000_001)
        #expect(resolution.model == "claude-opus-5")
        #expect(resolution.reason.contains("more sustainable quota pace"))
    }

    /// Pressure is period-relative, so the same usage/elapsed fractions compare identically
    /// for a five-hour session and a weekly allowance.
    @Test func quotaPaceScalesWithTheWindowLength() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func score(windowLength: TimeInterval) -> Double {
            IntelligenceRouter.Limits(
                providerUtilization: [.claudeCode: 50],
                providerResets: [.claudeCode: .init(
                    resetsAt: now.addingTimeInterval(windowLength * 0.6),
                    windowLength: windowLength)],
                asOf: now
            ).pacingScore(forModel: "claude-opus-5")
        }
        #expect(abs(score(windowLength: 5 * 3600) - 0.8) < 0.000_001)
        #expect(abs(score(windowLength: 7 * 86_400) - 0.8) < 0.000_001)
    }

    /// Pacing changes only sub-limit balancing. A full window remains a hard exclusion, and
    /// its reset metadata still lets the route explain how long that block lasts.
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
            claudeUsage: claude, codexUsage: codex, claudeRateLimit: nil, now: now)

        #expect(limits.providers == [.claudeCode, .codex])
        #expect(limits.contains(model: "gpt-5.6-sol"))
        let resolution = IntelligenceRouter.route(
            purpose: .backendImpl, level: .balanced,
            connected: [.claudeCode, .codex], limits: limits, fallback: fallback)
        #expect(!resolution.isAvailable)
        // The Claude session window is the first one back, 2h14m out.
        #expect(resolution.reason.contains("the first frees up in 2h 14m"))
    }

    /// Claude's two provider periods bind by pace, not by raw utilization. Here the 50%-used
    /// session is only 40% elapsed and therefore binds over an 80%-used week that is 90% elapsed.
    @Test func liveSnapshotsSelectTheMostPressuredWindow() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let sessionReset = now.addingTimeInterval(3 * 3600)
        let weeklyReset = now.addingTimeInterval(0.7 * 86_400)
        let limits = IntelligenceRouter.Limits(
            claudeUsage: SubscriptionUsage(
                fiveHour: UsageWindow(utilization: 50, resetsAt: sessionReset),
                sevenDay: UsageWindow(utilization: 80, resetsAt: weeklyReset),
                sevenDayFable: nil,
                sevenDayOpus: UsageWindow(utilization: 40, resetsAt: weeklyReset),
                sevenDaySonnet: nil),
            codexUsage: CodexUsage(weekly: CodexUsageWindow(
                utilization: 50, windowMinutes: 10_080, resetsAt: weeklyReset)),
            claudeRateLimit: nil, now: now)

        #expect(limits.providerUtilization[.claudeCode] == 50)
        #expect(limits.providerResets[.claudeCode]?.resetsAt == sessionReset)
        #expect(limits.modelResets["claude-opus-5"]?.resetsAt == weeklyReset)
        #expect(abs(limits.pacingScore(forModel: "claude-opus-5") - 0.8) < 0.000_001)
    }

    /// The other half of the cost/benefit rule: a *significant* competence gap keeps the
    /// preferred model no matter how lopsided the quota picture is. Balanced writing ranks
    /// Opus at 88 against Terra at 79 and Grok at 80 — both far outside the band — so a Claude
    /// account at 99% still routes to Opus rather than downgrading the work.
    @Test func significantCompetenceGapResistsEvenExtremeQuotaPressure() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let window: TimeInterval = 10_000
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 99, .codex: 0],
            providerResets: [.claudeCode: .init(
                resetsAt: now.addingTimeInterval(window * 0.5), windowLength: window)],
            asOf: now)
        let resolution = IntelligenceRouter.route(
            purpose: .writing, level: .balanced,
            connected: [.claudeCode, .codex, .grok], limits: limits,
            fallback: fallback)

        #expect(resolution.model == "claude-opus-5")
        #expect(resolution.competence == 88)
        #expect(!resolution.reason.contains("using quota faster"))
    }

    /// The specialist cells are no exception once the gap is genuinely marginal: Fable at 98
    /// and Sol at 94 sit exactly on the band edge, so a nearly-exhausted Claude window is a
    /// real reason to take the equivalent route on the idle provider. Grok, 15 points back,
    /// is never in that conversation.
    @Test func marginalSpecialistGapYieldsToAPressuredProvider() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let window: TimeInterval = 10_000
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 95, .codex: 0],
            providerResets: [.claudeCode: .init(
                resetsAt: now.addingTimeInterval(window * 0.5), windowLength: window)],
            asOf: now)
        let resolution = IntelligenceRouter.route(
            purpose: .planning, level: .max,
            connected: [.claudeCode, .codex, .grok], limits: limits,
            fallback: fallback)

        #expect(resolution.model == "gpt-5.6-sol")
        #expect(resolution.reason.contains("using quota faster than its period is passing"))

        // With both providers fresh, the specialist cell still holds its rank.
        let rested = IntelligenceRouter.route(
            purpose: .planning, level: .max,
            connected: [.claudeCode, .codex, .grok],
            limits: .init(providerUtilization: [.claudeCode: 0, .codex: 0]),
            fallback: fallback)
        #expect(rested.model == "claude-fable-5-1")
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

    @Test func modelFamilyWindowCanCreatePressureWithinAnOnPaceProvider() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let window: TimeInterval = 10_000
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 10],
            modelUtilization: ["claude-opus-5": 50],
            providerResets: [.claudeCode: .init(
                resetsAt: now.addingTimeInterval(window * 0.8), windowLength: window)],
            modelResets: ["claude-opus-5": .init(
                resetsAt: now.addingTimeInterval(window * 0.6), windowLength: window)],
            asOf: now)

        #expect(abs(limits.pacingScore(forModel: "claude-opus-5") - 0.8) < 0.000_001)
        #expect(limits.pacingScore(forModel: "claude-sonnet-5") == 1)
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

    /// Purpose pairs allowed to drift two tiers instead of one. `quickFix` is capped at
    /// *every* level — deliberately, so a "quick fix" can never turn into a scope-expanding
    /// refactor — and since Luna at `max` took the light stops that cap is now the cheap
    /// tier rather than the mid tier, while Debugging, Refactor, and the implementation and
    /// general rows climb to the top of theirs. That makes a quickFix↔heavy
    /// misclassification a two-tier move by construction, and does the same for the light
    /// writing stop against Debugging's analytical row, which never cheapens.
    ///
    /// Note the direction these actually fail in: the cheap row is the *predicted* purpose
    /// in the quickFix pairs and the *true* one in `debugging`↔`writing`, so the drift is a
    /// bounded overpay on a small task or a cap on a task the classifier already judged
    /// small — not a hard task silently landing on a toy model. It stays an allowlist rather
    /// than a loosened bound so every other pair keeps the one-tier guarantee.
    private let twoTierDriftPairs: [Set<PromptPurpose>] = [
        [.quickFix, .debugging],
        [.quickFix, .refactor],
        [.quickFix, .backendImpl],
        [.quickFix, .frontendImpl],
        [.quickFix, .general],
        [.debugging, .writing],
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

/// `IntelligenceRouter.Exclusion` is a caller-supplied "not this SKU" that the matrix knows nothing
/// about — Orchestra's way of keeping a supervisor's model away from the workers it spawns. What
/// these lock is its *softness*: it degrades the route the same way quota does (sibling in the same
/// cell first, lower level of the same purpose second) and is dropped, loudly, rather than allowed
/// to push a single-provider account onto the app default.
@Suite struct IntelligenceRouterExclusionTests {
    /// Deliberately not a matrix model, so "fell through to the default" is unmistakable — no cell
    /// can produce this SKU on its own.
    private let fallback = (model: "app-default-model", effort: "high")
    private let reserved = IntelligenceRouter.Exclusion(
        model: "claude-fable-5-1", reason: "reserved for the supervisor")

    /// The first stop is a sibling at the *same* level — the slider's ask is preserved, only the
    /// SKU moves.
    @Test func excludedPreferredResolvesToASiblingInTheSameCell() {
        let resolution = IntelligenceRouter.route(
            purpose: .planning, level: .max, connected: [.claudeCode, .codex, .grok],
            excluding: reserved, fallback: fallback)

        #expect(resolution.model != "claude-fable-5-1")
        #expect(resolution.isAvailable)
        #expect(
            IntelligenceRouter.matrix[.planning]?[.max]?
                .contains { $0.sku == resolution.model } == true,
            "an exclusion should not move the route out of the requested cell")
        #expect(resolution.reason.contains("claude-fable-5-1 is reserved for the supervisor"))
    }

    /// With one provider connected the sibling doesn't exist, so the walk drops a level within the
    /// same purpose. The point is that it lands on Planning · Deep's Claude candidate rather than on
    /// `fallback` — a reserved model costs the account a level, not the whole routing rail.
    @Test func excludedSoleCandidateDegradesWithinThePurposeNotToTheDefault() {
        let resolution = IntelligenceRouter.route(
            purpose: .planning, level: .max, connected: [.claudeCode],
            excluding: reserved, fallback: fallback)

        #expect(resolution.model == "claude-opus-5")
        #expect(resolution.effort == "high")
        #expect(resolution.model != fallback.model)
        #expect(resolution.isAvailable)
        #expect(resolution.reason.contains("claude-fable-5-1 is reserved for the supervisor"))
    }

    /// The last-resort case the exclusion is explicitly documented as losing: every Adversarial
    /// Review tier offers Claude exactly one SKU, so honoring the exclusion on a Claude-only account
    /// would leave nothing at all. The work proceeds on the excluded model and the reason says why.
    @Test func exclusionIsBypassedWhenItWouldLeaveNothingRunnable() {
        let resolution = IntelligenceRouter.route(
            purpose: .adversarialReview, level: .deep, connected: [.claudeCode],
            excluding: IntelligenceRouter.Exclusion(
                model: "claude-opus-5", reason: "reserved for the supervisor"),
            fallback: fallback)

        #expect(resolution.model == "claude-opus-5")
        #expect(resolution.isAvailable)
        #expect(
            resolution.reason.contains(
                "claude-opus-5 is reserved for the supervisor, but it is the only model this account can run"
            ))
    }

    /// Precedence: a pin is a provider preference, the exclusion is a structural rule, so the pin
    /// yields — but only because the pinned lane has nothing left to run, mirroring how a pin gives
    /// way to a usage limit.
    @Test func pinnedLaneYieldsWhenEverythingOnItIsExcluded() {
        let resolution = IntelligenceRouter.route(
            purpose: .adversarialReview, level: .deep, connected: [.claudeCode, .codex],
            pinned: .claudeCode,
            excluding: IntelligenceRouter.Exclusion(
                model: "claude-opus-5", reason: "reserved for the supervisor"),
            fallback: fallback)

        #expect(resolution.model == "gpt-5.6-sol")
        #expect(resolution.isAvailable)
        #expect(resolution.reason.contains("the pinned provider only offers models reserved"))
    }

    /// A pin that still has a runnable candidate keeps its lane: the exclusion removes a SKU, not a
    /// provider.
    @Test func pinnedLaneSurvivesAnExclusionItCanRouteAround() {
        let resolution = IntelligenceRouter.route(
            purpose: .planning, level: .max, connected: [.claudeCode, .codex],
            pinned: .claudeCode, excluding: reserved, fallback: fallback)

        #expect(BackendID.forModel(resolution.model) == .claudeCode)
        #expect(resolution.model != "claude-fable-5-1")
        #expect(resolution.isAvailable)
    }

    /// The whole grid, both directions: excluding a SKU the matrix never offers changes nothing, and
    /// excluding whatever the route just picked still returns something runnable. Together these are
    /// the softness guarantee — callers can hand the router an exclusion without checking first
    /// whether it can afford one.
    @Test func exclusionsNeverStrandARoute() {
        let combos: [Set<BackendID>] = [
            [.claudeCode], [.codex], [.grok],
            [.claudeCode, .codex], [.claudeCode, .grok], [.codex, .grok],
            [.claudeCode, .codex, .grok],
        ]
        for purpose in PromptPurpose.allCases {
            for level in IntelligenceLevel.allCases {
                for connected in combos {
                    let base = IntelligenceRouter.route(
                        purpose: purpose, level: level, connected: connected, fallback: fallback)
                    let irrelevant = IntelligenceRouter.route(
                        purpose: purpose, level: level, connected: connected,
                        excluding: IntelligenceRouter.Exclusion(
                            model: "not-a-routed-model", reason: "reserved for the supervisor"),
                        fallback: fallback)
                    #expect(
                        irrelevant.model == base.model && irrelevant.effort == base.effort
                            && irrelevant.reason == base.reason,
                        "\(purpose)/\(level) with \(connected) changed under an exclusion that matches nothing"
                    )

                    let excludingThePick = IntelligenceRouter.route(
                        purpose: purpose, level: level, connected: connected,
                        excluding: IntelligenceRouter.Exclusion(
                            model: base.model, reason: "reserved for the supervisor"),
                        fallback: fallback)
                    #expect(
                        excludingThePick.isAvailable,
                        "\(purpose)/\(level) with \(connected) lost its route to an exclusion")
                    #expect(
                        excludingThePick.model != fallback.model,
                        "\(purpose)/\(level) with \(connected) fell to the app default rather than degrading"
                    )
                }
            }
        }
    }
}

/// `IntelligenceLevel.effortToken` is the vocabulary an Orchestra supervisor states a delegated
/// task's ambition in: it names a rung in words every provider already speaks, and Nucleic reads it
/// back as a routing level. That only works while the two ladders stay aligned — a token that isn't
/// on `EffortLadder.efforts` would read as a plausible effort to the model and route nowhere, and a
/// reordering would quietly route every delegated task one stop off.
@Suite struct IntelligenceLevelEffortTokenTests {
    @Test func tokensAreTheEffortLadderInOrder() {
        #expect(IntelligenceLevel.allCases.map(\.effortToken) == EffortLadder.efforts)
    }

    @Test func everyTokenRoundTrips() {
        for level in IntelligenceLevel.allCases {
            #expect(IntelligenceLevel.fromEffortToken(level.effortToken) == level)
            // Whatever the model types around it, an on-ladder word still lands.
            #expect(IntelligenceLevel.fromEffortToken("  \(level.effortToken.uppercased()) ") == level)
        }
    }

    /// Off-ladder input is nil rather than a nearest guess, so callers fall back explicitly instead
    /// of silently landing on a stop the supervisor never asked for. `ultra` is deliberately absent:
    /// it's Codex's Pro-only wire value, which the router grants — not something a task requests.
    @Test func offLadderTokensAreRejected() {
        for token in ["", "ultra", "auto", "highest", "extreme", "1"] {
            #expect(IntelligenceLevel.fromEffortToken(token) == nil)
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
