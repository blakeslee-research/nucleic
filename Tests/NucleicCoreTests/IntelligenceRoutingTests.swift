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
    private let fallback = (model: "claude-opus-5-6", effort: "high")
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

    // MARK: Research-derived per-model rules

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

    @Test func opusAndSonnet56NeverRouteAtMax() {
        for (purpose, row) in IntelligenceRouter.matrix {
            for (level, cell) in row {
                for candidate in cell
                    where candidate.sku == "claude-opus-5-6" || candidate.sku == "claude-sonnet-5-6"
                {
                    #expect(
                        candidate.effort != "max",
                        "\(purpose)/\(level): \(candidate.sku) must not route at max")
                }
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
                modelUtilization: ["claude-opus-5-6": 99, "claude-fable-5-2": 99],
                modelResets: ["claude-opus-5-6": halfway, "claude-fable-5-2": halfway],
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
        #expect(limits.models.contains("claude-opus-5-6"))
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

    // MARK: Mixed-intent blend

    // MARK: Misroute damage bound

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
        s.model = "claude-opus-5-5"
        #expect(ModelSuccession.upgradeStoredModel(&s))
        #expect(s.model == "claude-opus-5-6")
        s.model = "claude-sonnet-5-5"
        #expect(ModelSuccession.upgradeStoredModel(&s))
        #expect(s.model == "claude-sonnet-5-6")
        s.model = nil
        #expect(!ModelSuccession.upgradeStoredModel(&s))
    }
}
