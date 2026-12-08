import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// Locks the Intelligence router's research-derived invariants: every purpose × level cell
/// resolves to a real, supported (model, effort) for every connected-provider combination;
/// cost never decreases as the slider rises; and the per-model rules hold for the whole
/// matrix (Fable only on the one long-horizon Planning Max cell, Sonnet never at `max` and
/// routed only on the middle stops it leads, frontend never off the Claude lane, Luna only ever at `max` because its top rung costs
/// what its middle one does, the top of every other model's ladder reserved for the top of the
/// slider, `ultra` only for a Pro account at Max on Sol) — so a future matrix edit can't
/// silently reintroduce the misrouting failure modes the slider exists to prevent. Where the
/// current matrix takes a deliberate exception to a rule, the exception is an explicit
/// allowlist here rather than a loosened bound, so anything *else* drifting the same way still
/// fails.
@Suite struct IntelligenceRoutingTests {
    private let allLevels = IntelligenceLevel.allCases
    private let allPurposes = PromptPurpose.allCases
    private let fallback = (model: "claude-opus-5-5", effort: "high")
    private let routedLanes: [BackendID] = [.claudeCode, .codex, .antigravity, .grok]
    /// Every subset of the routed lanes, the empty set first.
    private let connectedCombos: [Set<BackendID>] = {
        let lanes: [BackendID] = [.claudeCode, .codex, .antigravity, .grok]
        return (0..<(1 << lanes.count)).map { mask in
            Set(lanes.enumerated().filter { mask & (1 << $0.offset) != 0 }.map(\.element))
        }
    }()
    /// Every routed lane connected — a fresh account signed in everywhere.
    private let allLanes: Set<BackendID> = [.claudeCode, .codex, .antigravity, .grok]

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

    /// In-session presentation follows matrix presence. Grok is a graded, first-class backend, and
    /// Antigravity's Gemini SKUs are routed (graded through agy's ACP session options); only the
    /// generic ACP wrappers remain auto-only.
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

    /// Fable is the long-horizon specialist and now survives on exactly one cell — the Max stop
    /// of Planning, the only place its synthesis still leads the Claude lane. Opus 5.5 took the
    /// Refactor Max cell it used to share.
    @Test func fableOnlyOnThePlanningMaxCell() {
        for (purpose, row) in IntelligenceRouter.matrix {
            for (level, cell) in row {
                for candidate in cell where candidate.sku.hasPrefix("claude-fable") {
                    #expect(
                        level == .max && purpose == .planning,
                        "\(purpose)/\(level): Fable off its one specialist cell overpays")
                }
            }
        }
    }

    /// Opus 5.5's `max` rung costs far more than `xhigh` for no measurable gain, so the router
    /// never suggests it — a user who wants it overrides by hand.
    @Test func opusNeverRoutesAtMax() {
        for (purpose, row) in IntelligenceRouter.matrix {
            for (level, cell) in row {
                for candidate in cell where candidate.sku == "claude-opus-5-5" {
                    #expect(candidate.effort != "max", "\(purpose)/\(level) routes Opus 5.5 at max")
                }
            }
        }
    }

    /// Opus 5.5 at `high` or above is more capable than any Astra variant. Wherever Opus runs
    /// at `high`, `xhigh` or `max`, it must outscore and outrank every Astra candidate in the
    /// same cell, whatever effort Astra runs at.
    ///
    /// Two rows are exempt by name, both added in December 2026 on independent evidence that
    /// Astra leads Opus on that kind of work: `analysis` (AA-Omniscience accuracy 68.6 vs 65.5,
    /// AutomationBench-AA 77.2 vs 69.5, GDP.pdf 29.8 vs 26.2) and `mathScience` (HLE-Diamond
    /// 72.2 vs 67.9, Terminal-Bench-Science 78.1 vs 59.0, CritPt 71.5 vs 68.0). See
    /// docs/research/GEMINI4_ROUTING_2026-12.md. Every other row still holds the rule.
    @Test func opusAtHighOrAboveOutclassesEveryAstraVariant() {
        let heavy: Set<String> = ["high", "xhigh", "max"]
        let astraLedRows: Set<PromptPurpose> = [.analysis, .mathScience]
        for (purpose, row) in IntelligenceRouter.matrix where !astraLedRows.contains(purpose) {
            for (level, cell) in row {
                for (opusRank, opus) in cell.enumerated()
                where opus.sku == "claude-opus-5-5" && heavy.contains(opus.effort) {
                    for (astraRank, astra) in cell.enumerated() where astra.sku == "gpt-6-astra" {
                        #expect(
                            opus.competence > astra.competence,
                            "\(purpose)/\(level): Opus@\(opus.effort) scores at or under Astra@\(astra.effort)")
                        #expect(
                            opusRank < astraRank,
                            "\(purpose)/\(level): Opus@\(opus.effort) ranks under Astra@\(astra.effort)")
                    }
                }
            }
        }
    }

    /// Haiku 5.5 is routed only at the Quick stop and only at `high`. Past Quick the gap to
    /// Sonnet on agentic work is what the slider buys (Terminal-Bench 32.8 vs 61.8); at `max` its
    /// first token takes minutes and a task costs ~13× Luna's; and the two rows that refuse a
    /// cheap Quick stop — frontend's UI judgement and adversarial review — must never carry it.
    @Test func haikuOnlyOnTheQuickStopAtHighEffort() {
        for (purpose, row) in IntelligenceRouter.matrix {
            for (level, cell) in row {
                for candidate in cell where candidate.sku.hasPrefix("claude-haiku") {
                    #expect(candidate.sku == "claude-haiku-5-5", "\(purpose)/\(level): \(candidate.sku)")
                    #expect(level == .quick, "\(purpose)/\(level): Haiku past the Quick stop")
                    #expect(candidate.effort == "high", "\(purpose)/\(level): Haiku at \(candidate.effort)")
                    #expect(
                        ![PromptPurpose.frontendImpl, .adversarialReview].contains(purpose),
                        "\(purpose)/\(level): this row doesn't take a light Quick stop")
                }
            }
        }
    }

    /// On a fresh, fully connected account Haiku 5.5 takes every Quick stop it sits in, and an
    /// OpenAI-only account still resolves to Luna there — Haiku leading must not cost the Codex
    /// lane its coverage.
    @Test func haikuLeadsTheQuickStopOnAFreshAccount() {
        for purpose in allPurposes {
            let cell = IntelligenceRouter.matrix[purpose]?[.quick] ?? []
            guard cell.contains(where: { $0.sku == "claude-haiku-5-5" }) else { continue }
            let full = IntelligenceRouter.route(
                purpose: purpose, level: .quick,
                connected: allLanes, fallback: fallback)
            #expect(full.model == "claude-haiku-5-5", "\(purpose)/quick routes to \(full.model)")
            #expect(full.effort == "high")
            let codexOnly = IntelligenceRouter.route(
                purpose: purpose, level: .quick, connected: [.codex], fallback: fallback)
            #expect(codexOnly.model == "gpt-6-luna", "\(purpose)/quick on Codex: \(codexOnly.model)")
        }
    }

    /// The top of the ladder — anything past `high` — belongs at the top of the slider. `xhigh`
    /// is the ordinary Deep rung and is left alone; what this pins is `max`, the rung that only
    /// buys something when the level has genuinely asked for everything.
    ///
    /// Two standing exceptions, both allowlisted by name rather than loosened into a weaker
    /// bound, so anything *else* drifting the same way still fails:
    ///
    /// - **Luna at `max`.** On every other model `max` is a splurge; on Luna it is the only rung
    ///   where the model is competitive at all, its rungs are near-identical in price, and it
    ///   still lands a cost tier *below* everything it displaced — which the test asserts rather
    ///   than assumes, so the exemption expires if Luna ever stops being the cheap tier.
    /// - **Adversarial review at Deep.** The one row that doesn't cheapen at the low stops
    ///   (see the matrix comment) reaches the top rung one stop early, because a review that
    ///   can't see the flaw is worse than no review.
    @Test func topOfTheLadderReservedForTheTopOfTheSlider() {
        for (purpose, row) in IntelligenceRouter.matrix {
            for (level, cell) in row {
                for candidate in cell where candidate.effort == "max" {
                    if candidate.sku == "gpt-6-luna" {
                        #expect(
                            IntelligenceRouter.costTier(of: candidate.sku) == 0,
                            "Luna's max-effort exemption is priced on it staying the cheap tier")
                        continue
                    }
                    if purpose == .adversarialReview && level == .deep { continue }
                    #expect(
                        level == .max,
                        "\(purpose)/\(level): \(candidate.sku) at max effort below the top stop")
                }
            }
        }
    }

    /// Every Luna candidate in the matrix sits at `max`, without exception. Its rungs cost
    /// effectively the same and the top one measures well clear of the rest, so a Luna entry at
    /// any lower effort is strictly worse than the same entry at `max` — never a deliberate
    /// choice, always a transcription slip.
    @Test func lunaIsOnlyEverRoutedAtMaxEffort() {
        for (purpose, row) in IntelligenceRouter.matrix {
            for (level, cell) in row {
                for candidate in cell where candidate.sku == "gpt-6-luna" {
                    #expect(
                        candidate.effort == "max",
                        "\(purpose)/\(level): Luna at \(candidate.effort) is a free downgrade")
                }
            }
        }
        // And nothing in the resolution path can walk it back down either.
        for purpose in allPurposes {
            for level in allLevels {
                for connected in connectedCombos {
                    let r = IntelligenceRouter.route(
                        purpose: purpose, level: level, connected: connected, fallback: fallback)
                    if r.model == "gpt-6-luna" {
                        #expect(r.effort == "max", "\(purpose)/\(level) routed Luna at \(r.effort)")
                    }
                }
            }
        }
    }

    /// Frontend work is the row the Claude lane leads outright, at every level. The gap is held
    /// wider than `marginalCompetenceBand` on purpose, so this is not "Claude ranks first and
    /// hopefully survives the cost swap" — it is out of the swap's reach entirely, and stays
    /// that way under quota pressure on either provider.
    @Test func frontendAlwaysRoutesToClaude() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let window: TimeInterval = 10_000
        let halfway = IntelligenceRouter.Limits.ResetHorizon(
            resetsAt: now.addingTimeInterval(window * 0.5), windowLength: window)
        let pressures: [IntelligenceRouter.Limits] = [
            .init(),
            .init(
                providerUtilization: [.claudeCode: 95, .codex: 0, .antigravity: 0, .grok: 0],
                providerResets: [.claudeCode: halfway, .codex: halfway, .antigravity: halfway, .grok: halfway],
                asOf: now),
        ]
        for level in allLevels {
            guard let cell = IntelligenceRouter.matrix[.frontendImpl]?[level],
                let preferred = cell.first
            else {
                Issue.record("missing frontendImpl/\(level)")
                continue
            }
            #expect(
                BackendID.forModel(preferred.sku) == .claudeCode,
                "frontendImpl/\(level) no longer ranks Claude first")
            for other in cell.dropFirst() {
                #expect(
                    preferred.competence - other.competence
                        > IntelligenceRouter.marginalCompetenceBand,
                    """
                    frontendImpl/\(level): \(other.sku) at \(other.competence) is inside the swap \
                    band of \(preferred.sku) at \(preferred.competence)
                    """)
            }
            for limits in pressures {
                let r = IntelligenceRouter.route(
                    purpose: .frontendImpl, level: level,
                    connected: allLanes, limits: limits, fallback: fallback)
                #expect(
                    BackendID.forModel(r.model) == .claudeCode,
                    "frontendImpl/\(level) routed off Claude to \(r.model)")
            }
        }
    }

    /// Grok is a fallback lane: it ranks last in every cell, and no score, cost tier, quota
    /// pressure or provider incident on a primary lane routes to it while an Anthropic or OpenAI
    /// candidate in the cell can still run.
    @Test func grokIsOnlyAFallbackLane() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let window: TimeInterval = 10_000
        let halfway = IntelligenceRouter.Limits.ResetHorizon(
            resetsAt: now.addingTimeInterval(window * 0.5), windowLength: window)
        let pressures: [IntelligenceRouter.Limits] = [
            .init(),
            .init(
                providerUtilization: [.claudeCode: 95, .codex: 95, .antigravity: 95, .grok: 0],
                providerResets: [.claudeCode: halfway, .codex: halfway, .antigravity: halfway, .grok: halfway],
                asOf: now),
        ]
        let primaryCombos = connectedCombos.filter { !$0.isDisjoint(with: [.claudeCode, .codex, .antigravity]) }
        for purpose in allPurposes {
            for level in allLevels {
                let cell = IntelligenceRouter.matrix[purpose]?[level] ?? []
                let firstGrok = cell.firstIndex { BackendID.forModel($0.sku) == .grok }
                let lastPrimary = cell.lastIndex { BackendID.forModel($0.sku) != .grok }
                if let firstGrok, let lastPrimary {
                    #expect(firstGrok > lastPrimary, "\(purpose)/\(level) ranks Grok above a primary lane")
                }
                for connected in primaryCombos {
                    for limits in pressures {
                        for degraded in [Set<BackendID>(), [.claudeCode, .codex, .antigravity]] {
                            let r = IntelligenceRouter.route(
                                purpose: purpose, level: level, connected: connected,
                                degraded: degraded, limits: limits, fallback: fallback)
                            #expect(
                                BackendID.forModel(r.model) != .grok,
                                "\(purpose)/\(level) on \(connected) routed to \(r.model)")
                        }
                    }
                }
            }
        }
    }

    /// …but it still carries a Grok-only account, a Grok pin, and an account whose primary
    /// lanes are out of quota.
    @Test func grokStillCarriesRoutesThePrimaryLanesCannot() {
        let all = allLanes
        for purpose in allPurposes {
            for level in allLevels {
                let grokOnly = IntelligenceRouter.route(
                    purpose: purpose, level: level, connected: [.grok], fallback: fallback)
                #expect(grokOnly.model == "grok-4.7")
                #expect(grokOnly.reason.contains("fallback lane"))

                let pinned = IntelligenceRouter.route(
                    purpose: purpose, level: level, connected: all, pinned: [.grok],
                    fallback: fallback)
                #expect(pinned.model == "grok-4.7")
                #expect(!pinned.reason.contains("no Anthropic, OpenAI or Google model is available"))

                let exhausted = IntelligenceRouter.route(
                    purpose: purpose, level: level, connected: all,
                    limits: .init(providers: [.claudeCode, .codex, .antigravity]), fallback: fallback)
                #expect(exhausted.model == "grok-4.7")
                #expect(exhausted.reason.contains("usage limit"))
            }
        }
    }

    /// Where Sonnet 5.5 is the route on a fresh, fully connected account: the middle of the
    /// slider on the execution rows it measures at or above Opus on, and the frontend row up to
    /// Deep. Everywhere else it stays in the cell as the Claude lane — inside the band behind
    /// Luna on `quickFix` from Light up, and behind Opus on the reasoning-heavy stops. It is gone
    /// from the other Quick stops, where Haiku 5.5 is the Claude lane.
    @Test func sonnetCarriesTheMiddleStopsOfTheExecutionRows() {
        let expected: [PromptPurpose: Set<IntelligenceLevel>] = [
            .planning: [.light],
            .backendImpl: [.light, .balanced],
            .frontendImpl: [.quick, .light, .balanced, .deep],
            .refactor: [.light],
            .debugging: [.light, .balanced],
            .writing: [.light, .balanced],
            .general: [.light, .balanced],
        ]
        for purpose in allPurposes {
            for level in allLevels {
                let r = IntelligenceRouter.route(
                    purpose: purpose, level: level,
                    connected: allLanes, fallback: fallback)
                let routesSonnet = r.model.hasPrefix("claude-sonnet")
                #expect(
                    routesSonnet == (expected[purpose]?.contains(level) ?? false),
                    "\(purpose)/\(level) routes to \(r.model)")
            }
        }
    }

    /// Sonnet 5.5 spends more and scores lower at `max` than at `xhigh` (FrontierCode 46.2 vs
    /// 52.1), so no cell may ask for it, even at the Max stop.
    @Test func sonnetIsNeverRoutedAtMaxEffort() {
        for (purpose, row) in IntelligenceRouter.matrix {
            for (level, cell) in row {
                for candidate in cell where candidate.sku.hasPrefix("claude-sonnet") {
                    #expect(
                        candidate.effort != "max",
                        "\(purpose)/\(level): Sonnet at max costs more for less")
                }
            }
        }
    }

    /// …and a Claude-only account gets the cell's single Claude candidate at its own level, so
    /// Luna or Sol taking the *route* never costs the Claude lane its coverage.
    @Test func claudeOnlyAccountsKeepTheirLaneInEveryCell() {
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
        // Review · Max is the one ultra-eligible cell where Sol is the Codex lane's *only*
        // candidate, so a Codex-pinned account lands on it rather than on Astra.
        let pro = IntelligenceRouter.route(
            purpose: .review, level: .max, connected: [.codex],
            codexPro: true, fallback: fallback)
        #expect(pro.model == "gpt-6.1-sol" && pro.effort == "ultra")
        // No Pro → stays max; below Max → stays on its own rung even for Pro.
        let free = IntelligenceRouter.route(
            purpose: .review, level: .max, connected: [.codex],
            codexPro: false, fallback: fallback)
        #expect(free.model == "gpt-6.1-sol" && free.effort == "max")
        let deep = IntelligenceRouter.route(
            purpose: .review, level: .deep, connected: [.codex],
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
                modelUtilization: ["claude-opus-5-5": 99, "claude-fable-5-2": 99],
                modelResets: ["claude-opus-5-5": halfway, "claude-fable-5-2": halfway],
                asOf: now),
            // The Google lane under pressure, and the other two pressured while it is not.
            .init(
                providerUtilization: [.antigravity: 99],
                providerResets: [.antigravity: halfway], asOf: now),
            .init(
                providerUtilization: [.claudeCode: 99, .codex: 99, .antigravity: 0],
                providerResets: [.claudeCode: halfway, .codex: halfway, .antigravity: halfway],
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
                        connected: allLanes, limits: limits,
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
        // Grok 4.7 carries the full ladder — the matrix routes it at `xhigh` and `max` on the
        // analytical rows. Grok Build, the agentic SKU, still stops at `high`.
        #expect(
            EffortLadder.efforts(for: "grok-4.7")
                == ["low", "medium", "high", "xhigh", "max"])
        #expect(EffortLadder.clampedEffort("max", for: "grok-4.7") == "max")
        #expect(EffortLadder.efforts(for: "grok-build") == ["low", "medium", "high"])
        #expect(EffortLadder.clampedEffort("xhigh", for: "grok-build") == "high")
        // Neither gets Sol's Pro-only wire mode.
        for grok in ["grok-4.7", "grok-build"] {
            #expect(!EffortLadder.efforts(for: grok, codexPro: true).contains("ultra"))
        }
        for wrapper in ["opencode", "openclaw", "hermes", "cursor-agent", "antigravity", "acp-agent"] {
            #expect(
                EffortLadder.efforts(for: wrapper) == ["auto"],
                "\(wrapper) should still expose only Auto")
        }
    }

    @Test func gpt6ExposesMaxIndependentOfProPlan() {
        for sku in ["gpt-6-astra", "gpt-6.1-sol", "gpt-6-luna"] {
            #expect(EffortLadder.efforts(for: sku, codexPro: false).last == "max")
        }
        #expect(!EffortLadder.efforts(for: "gpt-5.5", codexPro: true).contains("max"))
        #expect(
            EffortLadder.efforts(for: "gpt-6.1-sol", codexPro: true)
                == ["low", "medium", "high", "xhigh", "max", "ultra"])
    }

    /// GPT-6 Astra is the analytical specialist: it is fully routed and listed in the picker, it
    /// is the Codex lane's Adversarial review model, and it carries the full GPT ladder up to `max`
    /// — but `ultra` stays Sol's alone, because that wire mode is a Sol-only Pro feature.
    @Test func gpt6AstraIsRoutedAndCarriesMaxButNotUltra() {
        #expect(EffortLadder.supportsMaxEffort("gpt-6-astra"))
        #expect(EffortLadder.efforts(for: "gpt-6-astra", codexPro: false).last == "max")
        #expect(!EffortLadder.efforts(for: "gpt-6-astra", codexPro: true).contains("ultra"))

        // Astra is the Codex lane's answer on every Adversarial review stop above Quick, and it
        // reaches the top of its own ladder at the top of the slider.
        for level in [IntelligenceLevel.light, .balanced, .deep, .max] {
            let route = IntelligenceRouter.route(
                purpose: .adversarialReview, level: level, connected: [.codex],
                pinned: [], fallback: fallback)
            #expect(
                route.model == "gpt-6-astra",
                "adversarialReview/\(level) should stay on the analytical specialist")
        }
        let top = IntelligenceRouter.route(
            purpose: .adversarialReview, level: .max, connected: [.codex],
            pinned: [], fallback: fallback)
        #expect(top.effort == "max")

        // And it never leaks `ultra`, on any cell it is routed into, Pro plan or not.
        for purpose in allPurposes {
            for level in allLevels {
                for connected in connectedCombos {
                    for pinned in [Set<BackendID>()] + routedLanes.map { Set([$0]) } {
                        let route = IntelligenceRouter.route(
                            purpose: purpose, level: level, connected: connected,
                            pinned: pinned, codexPro: true, fallback: fallback)
                        if route.model == "gpt-6-astra" {
                            #expect(
                                route.effort != "ultra",
                                "\(purpose)/\(level) handed Astra Sol's Pro-only wire mode")
                        }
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
                    pinned: [.claudeCode], fallback: fallback)
                #expect(BackendID.forModel(claude.model) == .claudeCode)
                let codex = IntelligenceRouter.route(
                    purpose: purpose, level: level, connected: [.claudeCode, .codex],
                    pinned: [.codex], fallback: fallback)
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
        // Deep review prefers Sol; a Codex incident flips it to the Claude lane.
        let healthy = IntelligenceRouter.route(
            purpose: .review, level: .deep, connected: [.claudeCode, .codex],
            fallback: fallback)
        #expect(healthy.model == "gpt-6.1-sol")
        let demoted = IntelligenceRouter.route(
            purpose: .review, level: .deep, connected: [.claudeCode, .codex],
            degraded: [.codex], fallback: fallback)
        #expect(BackendID.forModel(demoted.model) == .claudeCode)
        // Everything degraded → the original ranking stands rather than resolving nothing.
        let allDown = IntelligenceRouter.route(
            purpose: .review, level: .deep, connected: [.claudeCode, .codex],
            degraded: [.claudeCode, .codex], fallback: fallback)
        #expect(allDown.model == healthy.model)
    }

    // MARK: Adversarial review

    /// The row's reason for existing: an explicitly adversarial pass gets the strongest
    /// analytical model on whatever lane the account has, at *every* stop — a model that can't
    /// see the flaw doesn't return a cheaper review, it returns "looks fine". The Claude and
    /// Grok lanes each have one analytical flagship and pin it the whole way up. The Codex lane
    /// has two: Sol carries the Quick stop, and Astra — the specialist this row exists for —
    /// takes over from Light up. The slider then buys reasoning depth on whichever model it
    /// lands on, so effort never falls while the lane stays on one model.
    @Test func adversarialReviewHoldsTheTopAnalyticalModelAtEveryStop() {
        var expected: [BackendID: [IntelligenceLevel: String]] = [
            .claudeCode: [:], .codex: [:], .antigravity: [:], .grok: [:],
        ]
        for level in allLevels {
            expected[.claudeCode]?[level] = "claude-opus-5-5"
            expected[.grok]?[level] = "grok-4.7"
            expected[.codex]?[level] = level == .quick ? "gpt-6.1-sol" : "gpt-6-astra"
            // The Google lane's strongest analytical model at every stop: no Hydrogen here.
            expected[.antigravity]?[level] = "gemini-4-neon"
        }
        for lane in routedLanes {
            var previousEffort = -1
            var previousModel = ""
            for level in allLevels {
                let r = IntelligenceRouter.route(
                    purpose: .adversarialReview, level: level, connected: [lane],
                    fallback: fallback)
                #expect(
                    r.model == expected[lane]?[level], "\(lane)/\(level) resolved \(r.model)")
                let rung = EffortLadder.efforts.firstIndex(of: r.effort) ?? -1
                // Stepping up to a stronger model is an upgrade even when it starts on a lower
                // rung, so the ladder bound only applies within a run of one model.
                if r.model == previousModel {
                    #expect(rung >= previousEffort, "\(lane): effort dropped at \(level)")
                }
                previousEffort = rung
                previousModel = r.model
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

    /// At the top stop the row spends the top of each lane's routed ladder: `xhigh` on Opus, which
    /// is never routed at `max`, and `max` on Astra. Astra outranks Sol here by more than the
    /// marginal band, so a Pro account gets Astra at `max` rather than Sol's `ultra` — the wire
    /// mode is worth less than the stronger analytical model.
    @Test func adversarialReviewTopStopReachesTheTopOfTheLadder() {
        let claude = IntelligenceRouter.route(
            purpose: .adversarialReview, level: .max, connected: [.claudeCode],
            fallback: fallback)
        #expect(claude.model == "claude-opus-5-5" && claude.effort == "xhigh")
        let pro = IntelligenceRouter.route(
            purpose: .adversarialReview, level: .max, connected: [.codex],
            codexPro: true, fallback: fallback)
        #expect(pro.model == "gpt-6-astra" && pro.effort == "max")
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
        #expect(limits.models.contains("claude-opus-5-5"))
        #expect(limits.models.contains("claude-fable-5-2"))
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
            purpose: .review, level: .deep,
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
        #expect(limits.contains(model: "claude-fable-5-2"))
        #expect(!limits.contains(model: "claude-opus-5-5"))

        // The top of the planning row is the one cell Fable still holds, and Astra sits right
        // behind it there, so an account with both lanes never notices the exhausted window.
        let unpinned = IntelligenceRouter.route(
            purpose: .planning, level: .max,
            connected: [.claudeCode, .codex], limits: limits,
            fallback: fallback)
        #expect(unpinned.model == "gpt-6-astra")

        // Pinned to Claude it does bite, and the pin holds: a model-family window is exactly
        // that, so the walk drops to the next stop of the same purpose and lands on the Claude
        // lane's Deep candidate rather than abandoning the pin or reporting the whole provider
        // blocked. The exhausted window costs this account a level, not its lane.
        let pinned = IntelligenceRouter.route(
            purpose: .planning, level: .max,
            connected: [.claudeCode, .codex], pinned: [.claudeCode], limits: limits,
            fallback: fallback)
        #expect(pinned.model == "claude-opus-5-5")
        #expect(pinned.effort == "high")
        #expect(pinned.isAvailable)
        #expect(pinned.reason.contains("usage limit"))
    }

    /// A high utilization percentage by itself says nothing about pressure: without the
    /// period's length, reset, and snapshot time there is no rate to compare with quota.
    @Test func utilizationAloneDoesNotCreateQuotaPressure() {
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 0, .codex: 90])
        let resolution = IntelligenceRouter.route(
            purpose: .review, level: .deep,
            connected: [.claudeCode, .codex], limits: limits,
            fallback: fallback)

        #expect(limits.pacingScore(forModel: "gpt-6.1-sol") == 1)
        #expect(resolution.model == "gpt-6.1-sol")
    }

    @Test func planSizeMetadataDoesNotCreateQuotaPressure() {
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 0, .codex: 0],
            planWeights: [.claudeCode: 6, .codex: 2])
        let resolution = IntelligenceRouter.route(
            purpose: .review, level: .deep,
            connected: [.claudeCode, .codex], limits: limits,
            fallback: fallback)

        #expect(limits.planWeights[.claudeCode] == 6)
        #expect(resolution.model == "gpt-6.1-sol")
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
            purpose: .review, level: .deep,
            connected: [.claudeCode, .codex], limits: limits,
            fallback: fallback)

        #expect(abs(limits.pacingScore(forModel: "gpt-6.1-sol") - 0.8) < 0.000_001)
        #expect(limits.pacingScore(forModel: "claude-opus-5-5") == 1)
        #expect(resolution.model == "claude-opus-5-5")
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
            purpose: .review, level: .deep,
            connected: [.claudeCode, .codex], limits: limits,
            fallback: fallback)
        #expect(resolution.model == "claude-opus-5-5")
        #expect(limits.modelUtilization["claude-fable-5-2"] == 80)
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
            purpose: .review, level: .deep,
            connected: [.claudeCode, .codex], limits: limits,
            fallback: fallback)

        #expect(abs(limits.pacingScore(forModel: "claude-opus-5-5") - 1) < 0.000_001)
        #expect(abs(limits.pacingScore(forModel: "gpt-6.1-sol") - 1) < 0.000_001)
        #expect(resolution.model == "gpt-6.1-sol")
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
            purpose: .review, level: .deep,
            connected: [.claudeCode, .codex], limits: limits,
            fallback: fallback)

        #expect(abs(limits.pacingScore(forModel: "claude-opus-5-5") - 0.875) < 0.000_001)
        #expect(abs(limits.pacingScore(forModel: "gpt-6.1-sol") - (2.0 / 3.0)) < 0.000_001)
        #expect(resolution.model == "claude-opus-5-5")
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
            ).pacingScore(forModel: "claude-opus-5-5")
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
        #expect(limits.contains(model: "gpt-6.1-sol"))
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
        #expect(limits.modelResets["claude-opus-5-5"]?.resetsAt == weeklyReset)
        #expect(abs(limits.pacingScore(forModel: "claude-opus-5-5") - 0.8) < 0.000_001)
    }

    /// The other half of the cost/benefit rule: a *significant* competence gap keeps the
    /// preferred model no matter how lopsided the quota picture is. Deep frontend ranks Sonnet 5.5
    /// at 95 against Astra at 90, Sol at 89 and Grok at 84 — the nearest of them 5 points back,
    /// one past the band — so a Claude account at 99% still routes to Sonnet rather than
    /// downgrading the work. That ≥5 gap is the whole reason the frontend row is spelled the
    /// way it is.
    @Test func significantCompetenceGapResistsEvenExtremeQuotaPressure() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let window: TimeInterval = 10_000
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 99, .codex: 0],
            providerResets: [.claudeCode: .init(
                resetsAt: now.addingTimeInterval(window * 0.5), windowLength: window)],
            asOf: now)
        let resolution = IntelligenceRouter.route(
            purpose: .frontendImpl, level: .deep,
            connected: [.claudeCode, .codex, .grok], limits: limits,
            fallback: fallback)

        #expect(resolution.model == "claude-sonnet-5-5")
        #expect(resolution.competence == 95)
        #expect(!resolution.reason.contains("using quota faster"))
    }

    /// The specialist cells are no exception once the gap is genuinely marginal: at the top of
    /// the planning row Fable at 99 and Astra at 97 sit inside the band, so with both providers
    /// fresh the cheaper Astra takes the equivalent route — and a nearly-exhausted Codex window
    /// is a real reason to hand it back to Fable on the idle provider, even though Fable is a
    /// cost tier dearer. Grok, 15 points back, is never in that conversation.
    @Test func marginalSpecialistGapYieldsToAPressuredProvider() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let window: TimeInterval = 10_000
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.codex: 95, .claudeCode: 0],
            providerResets: [.codex: .init(
                resetsAt: now.addingTimeInterval(window * 0.5), windowLength: window)],
            asOf: now)
        let resolution = IntelligenceRouter.route(
            purpose: .planning, level: .max,
            connected: [.claudeCode, .codex, .grok], limits: limits,
            fallback: fallback)

        #expect(resolution.model == "claude-fable-5-2")

        // With both providers fresh, the in-band cost call hands the cell to Astra.
        let rested = IntelligenceRouter.route(
            purpose: .planning, level: .max,
            connected: [.claudeCode, .codex, .grok],
            limits: .init(providerUtilization: [.claudeCode: 0, .codex: 0]),
            fallback: fallback)
        #expect(rested.model == "gpt-6-astra")
        #expect(rested.reason.contains("one cost tier cheaper"))
    }

    @Test func familyCapacityContributesToModelWorthwhileScore() {
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 10, .codex: 20],
            modelUtilization: ["claude-opus-5-5": 95])
        #expect(
            abs((limits.availableCapacity(forModel: "claude-opus-5-5") ?? -1) - 0.05)
                < 0.000_001)
        #expect(
            abs((limits.availableCapacity(forModel: "claude-sonnet-5-5") ?? -1) - 0.9)
                < 0.000_001)
        #expect(
            abs((limits.availableCapacity(forModel: "gpt-6.1-sol") ?? -1) - 0.8)
                < 0.000_001)
    }

    @Test func modelFamilyWindowCanCreatePressureWithinAnOnPaceProvider() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let window: TimeInterval = 10_000
        let limits = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 10],
            modelUtilization: ["claude-opus-5-5": 50],
            providerResets: [.claudeCode: .init(
                resetsAt: now.addingTimeInterval(window * 0.8), windowLength: window)],
            modelResets: ["claude-opus-5-5": .init(
                resetsAt: now.addingTimeInterval(window * 0.6), windowLength: window)],
            asOf: now)

        #expect(abs(limits.pacingScore(forModel: "claude-opus-5-5") - 0.8) < 0.000_001)
        #expect(limits.pacingScore(forModel: "claude-sonnet-5-5") == 1)
    }

    @Test func quotaTemporarilyOverridesProviderPin() {
        let resolution = IntelligenceRouter.route(
            purpose: .planning, level: .balanced,
            connected: [.claudeCode, .codex], pinned: [.claudeCode],
            limits: .init(providers: [.claudeCode]), fallback: fallback)
        #expect(BackendID.forModel(resolution.model) == .codex)
        #expect(resolution.reason.contains("pinned provider"))
    }

    @Test func modelFamilyLimitUsesNearestSamePurposeMatch() {
        let resolution = IntelligenceRouter.route(
            purpose: .planning, level: .balanced,
            connected: [.claudeCode], pinned: [.claudeCode],
            limits: .init(models: ["claude-opus-5-5"]), fallback: fallback)
        #expect(resolution.model == "claude-sonnet-5-5")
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

    /// Balanced is a stop where Writing and Refactor sit a tier apart on the Claude lane:
    /// Sonnet 5.5 carries Balanced writing, while Balanced refactoring is already Opus work.
    @Test func mixedIntentRaisesPrimaryToSecondaryCostFloor() {
        let primary = IntelligenceRouter.route(
            purpose: .writing, level: .balanced, connected: [.claudeCode],
            fallback: fallback)
        let secondary = IntelligenceRouter.route(
            purpose: .refactor, level: .balanced, connected: [.claudeCode],
            fallback: fallback)
        let mixed = IntelligenceRouter.routeMixed(
            primary: .writing, secondary: .refactor, level: .balanced,
            connected: [.claudeCode], fallback: fallback)

        #expect(IntelligenceRouter.costTier(of: primary.model) == 1)
        #expect(IntelligenceRouter.costTier(of: secondary.model) == 2)
        #expect(IntelligenceRouter.costTier(of: mixed.model) == 2)
        #expect(mixed.purpose == .writing)
        #expect(mixed.level == .balanced)
        #expect(mixed.reason.contains("\(PromptPurpose.writing.displayName) + \(PromptPurpose.refactor.displayName)"))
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
    /// misclassification a two-tier move by construction.
    ///
    /// The two `debugging` pairs have a different cause, and it is the same one twice:
    /// Debugging is the only row whose *Light* stop already costs the mid tier on the GPT
    /// lane, because root-causing is analytical work the slider's low stops can't cheapen.
    /// Writing and Frontend both take Luna there — Writing because prose is what Luna is
    /// cheapest at, Frontend because the row is pinned to Claude and Luna is only its GPT
    /// backfill — so a Codex-only account reading one of those as the other moves two tiers
    /// at that one stop.
    ///
    /// It stays an allowlist rather than a loosened bound so every other pair keeps the
    /// one-tier guarantee.
    private let twoTierDriftPairs: [Set<PromptPurpose>] = [
        [.quickFix, .debugging],
        [.quickFix, .refactor],
        [.quickFix, .backendImpl],
        [.quickFix, .frontendImpl],
        [.quickFix, .general],
        [.debugging, .writing],
        [.debugging, .frontendImpl],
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
        model: "claude-fable-5-2", reason: "reserved for the supervisor")

    /// The first stop is a sibling at the *same* level — the slider's ask is preserved, only the
    /// SKU moves. Planning · Max is where that is visible: excluding Astra, which a fresh connected
    /// account would otherwise swap to, leaves Fable, the preferred entry of the very same cell.
    @Test func excludedPreferredResolvesToASiblingInTheSameCell() {
        let resolution = IntelligenceRouter.route(
            purpose: .planning, level: .max, connected: [.claudeCode, .codex, .grok],
            excluding: IntelligenceRouter.Exclusion(
                model: "gpt-6-astra", reason: "reserved for the supervisor"),
            fallback: fallback)

        #expect(resolution.model == "claude-fable-5-2")
        #expect(resolution.isAvailable)
        #expect(
            IntelligenceRouter.matrix[.planning]?[.max]?
                .contains { $0.sku == resolution.model } == true,
            "an exclusion should not move the route out of the requested cell")
    }

    /// With one provider connected the sibling doesn't exist, so the walk drops a level within the
    /// same purpose. The point is that it lands on Planning · Deep's Claude candidate rather than on
    /// `fallback` — a reserved model costs the account a level, not the whole routing rail.
    @Test func excludedSoleCandidateDegradesWithinThePurposeNotToTheDefault() {
        let resolution = IntelligenceRouter.route(
            purpose: .planning, level: .max, connected: [.claudeCode],
            excluding: reserved, fallback: fallback)

        #expect(resolution.model == "claude-opus-5-5")
        #expect(resolution.effort == "high")
        #expect(resolution.model != fallback.model)
        #expect(resolution.isAvailable)
        #expect(resolution.reason.contains("claude-fable-5-2 is reserved for the supervisor"))
    }

    /// The last-resort case the exclusion is explicitly documented as losing: every Adversarial
    /// Review tier offers Claude exactly one SKU, so honoring the exclusion on a Claude-only account
    /// would leave nothing at all. The work proceeds on the excluded model and the reason says why.
    @Test func exclusionIsBypassedWhenItWouldLeaveNothingRunnable() {
        let resolution = IntelligenceRouter.route(
            purpose: .adversarialReview, level: .deep, connected: [.claudeCode],
            excluding: IntelligenceRouter.Exclusion(
                model: "claude-opus-5-5", reason: "reserved for the supervisor"),
            fallback: fallback)

        #expect(resolution.model == "claude-opus-5-5")
        #expect(resolution.isAvailable)
        #expect(
            resolution.reason.contains(
                "claude-opus-5-5 is reserved for the supervisor, but it is the only model this account can run"
            ))
    }

    /// Precedence: a pin is a provider preference, the exclusion is a structural rule, so the pin
    /// yields — but only because the pinned lane has nothing left to run, mirroring how a pin gives
    /// way to a usage limit.
    @Test func pinnedLaneYieldsWhenEverythingOnItIsExcluded() {
        let resolution = IntelligenceRouter.route(
            purpose: .adversarialReview, level: .deep, connected: [.claudeCode, .codex],
            pinned: [.claudeCode],
            excluding: IntelligenceRouter.Exclusion(
                model: "claude-opus-5-5", reason: "reserved for the supervisor"),
            fallback: fallback)

        #expect(resolution.model == "gpt-6-astra")
        #expect(resolution.isAvailable)
        #expect(resolution.reason.contains("the pinned provider only offers models reserved"))
    }

    /// A pin that still has a runnable candidate keeps its lane: the exclusion removes a SKU, not a
    /// provider.
    @Test func pinnedLaneSurvivesAnExclusionItCanRouteAround() {
        let resolution = IntelligenceRouter.route(
            purpose: .planning, level: .max, connected: [.claudeCode, .codex],
            pinned: [.claudeCode], excluding: reserved, fallback: fallback)

        #expect(BackendID.forModel(resolution.model) == .claudeCode)
        #expect(resolution.model != "claude-fable-5-2")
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

@Suite("Model succession")
struct ModelSuccessionTests {
    @Test func upgradesRetiredStoredModelAndLeavesOthers() {
        var s = Session(
            id: .generate(), projectID: .generate(), backend: .claudeCode, title: "t",
            transcriptPath: "/t",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        s.model = "claude-fable-5-1"
        #expect(ModelSuccession.upgradeStoredModel(&s))
        #expect(s.model == "claude-fable-5-2")
        #expect(!ModelSuccession.upgradeStoredModel(&s))
        s.model = nil
        #expect(!ModelSuccession.upgradeStoredModel(&s))
    }
}
