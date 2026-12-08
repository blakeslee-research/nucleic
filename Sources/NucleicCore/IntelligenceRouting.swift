import Foundation
import HydrangeaProtocol

/// The per-model effort capability rules, extracted from the app-layer `ModelCatalog` so the
/// Intelligence router (and its tests) can live in NucleicCore. `ModelCatalog` keeps thin
/// delegating wrappers, so every existing call site — and the wire catalog projection — is
/// unchanged. First slice of the catalog-by-BackendID refactor flagged in
/// docs/GROK_ADAPTER.md §"Known design debt".
public enum EffortLadder {
    /// Ordinary effort levels, ordered lowest → highest. A given model supports a *prefix*
    /// of these (see `efforts(for:codexPro:)`).
    public static let efforts: [String] = ["low", "medium", "high", "xhigh", "max"]
    /// Codex's wire value for the Pro-only GPT-6.1 Sol mode (displayed "Pro").
    public static let proEffort = "ultra"
    /// The single "Auto" reasoning mode used by the ACP wrapper agents: the agent picks its
    /// own thinking depth, so the only API-level choice is `auto` (cosmetic — never sent).
    public static let autoEfforts: [String] = ["auto"]
    /// Effort when nothing else is stored or supported (mirrored by
    /// `ModelCatalog.fallbackEffort`).
    public static let fallbackEffort = "high"

    /// The backends whose agents expose only the single "Auto" reasoning — the ACP wrapper
    /// agents, which don't take a `reasoning_effort`-style flag. Individual SKUs on those
    /// backends can still opt into a graded ladder (see `gradedReasoningModels`).
    public static let autoReasoningBackends: Set<BackendID> = [
        .opencode, .openclaw, .hermes, .cursorAgent, .antigravity, .acp,
    ]

    /// SKUs that expose a graded reasoning ladder. Both Grok entries use the first-class
    /// headless backend, which passes the selected level through `--reasoning-effort`. The Gemini 4
    /// SKUs run on the Antigravity ACP backend, which selects the model and its thinking level
    /// through agy's ACP session options (`ACPProtocol.modelSelectionRequests`); the generic
    /// `antigravity` SKU stays "Auto" (agy's own default model and level).
    public static let gradedReasoningModels: Set<String> = [
        "grok-4.7", "grok-build", "gemini-4-neon", "gemini-4-carbon", "gemini-4-hydrogen",
    ]

    /// The effort levels `sku` actually supports for this account. ACP wrappers expose only
    /// "Auto" (except `gradedReasoningModels`); GPT-6-and-later models support "max"
    /// (`supportsMaxEffort`); a ChatGPT Pro account additionally gets Sol's `ultra` wire mode;
    /// older Codex models top out at "xhigh"; Grok Build tops out at "high".
    public static func efforts(for sku: String, codexPro: Bool = false) -> [String] {
        if !gradedReasoningModels.contains(sku), let backend = BackendID.forModel(sku),
            autoReasoningBackends.contains(backend)
        {
            return autoEfforts
        }
        if sku == "gpt-6.1-sol", codexPro {
            return efforts + [proEffort]
        }
        guard let cap = effortCap(for: sku), let idx = efforts.firstIndex(of: cap) else {
            return efforts
        }
        return Array(efforts[...idx])
    }

    /// Whether `sku` is a Codex model whose reasoning ladder reaches `max`, rather than stopping
    /// at the older generation's `xhigh` cap: the GPT-6 family and everything after it.
    ///
    /// Public because `CodexAppServerBackend.acceptedReasoningEffort` gates the same wire value on
    /// the same rule — the two used to spell the prefix separately, so a new SKU could be offered
    /// `max` in the picker and then have it dropped on the way to Codex.
    public static func supportsMaxEffort(_ sku: String?) -> Bool {
        guard let sku else { return false }
        return sku.hasPrefix("gpt-6")
    }

    /// Highest effort `sku` supports, or `nil` for the full range.
    private static func effortCap(for sku: String) -> String? {
        if supportsMaxEffort(sku) { return "max" }
        // Grok Build is the agentic SKU: it exposes reasoning modes only up to "high". Grok 4.7
        // does carry the full ladder (the matrix routes it at "xhigh" and "max" on the analytical
        // rows), so the cap is per-SKU rather than per-lane.
        if sku == "grok-build" { return "high" }
        // Gemini 4 thinking levels as Antigravity offers them (antigravity.google/docs/models):
        // Neon and Hydrogen go up to Extra (`xhigh`); Carbon stops at High. None has a `max`.
        if sku == "gemini-4-neon" || sku == "gemini-4-hydrogen" { return "xhigh" }
        if sku == "gemini-4-carbon" { return "high" }
        return BackendID.forModel(sku) == .codex ? "xhigh" : nil
    }

    /// Clamp `effort` to what `sku` supports, so switching to a model with a lower cap can't
    /// leave an unsupported level selected. Orchestra is an orchestration mode, not an API
    /// level — valid for every model (it resolves to `xhigh` on the host), so it's preserved.
    public static func clampedEffort(_ effort: String, for sku: String, codexPro: Bool = false) -> String {
        if OrchestrationMode.isOrchestra(effort) { return effort }
        let supported = efforts(for: sku, codexPro: codexPro)
        return supported.contains(effort) ? effort : (supported.last ?? fallbackEffort)
    }
}

/// Intelligence-routing provenance carried on a `Session` — pure transparency for the
/// "why this model" UI. It is created with a routed chat and rewritten when the in-session
/// Intelligence slider changes level; a deliberate manual model pick clears it.
public struct RoutingNote: Sendable, Equatable {
    public var purpose: PromptPurpose
    public var level: IntelligenceLevel
    public var reason: String

    public init(purpose: PromptPurpose, level: IntelligenceLevel, reason: String) {
        self.purpose = purpose
        self.level = level
        self.reason = reason
    }

    public init(_ resolution: IntelligenceRouter.Resolution) {
        self.init(
            purpose: resolution.purpose, level: resolution.level, reason: resolution.reason)
    }
}

/// Purpose × level → concrete (model, effort). The routing knowledge is a hand-encoded matrix
/// grounded in the September-2026 model research that followed the Opus 5.5 / GPT-6 / Grok 4.7
/// releases (see the per-cell comments). The shape of it:
///
/// - **Opus 5.5** carries the heavy Claude lane: the Balanced-and-up cells on the rows that
///   reward sustained reasoning (`refactor`, `planning` below Max, `review` at Max, and
///   `adversarialReview` from Balanced up), and Deep and Max everywhere Sonnet 5.5 carries the
///   middle stops (`backendImpl`, `debugging`, `writing`, `general`; Max only on `frontendImpl`).
/// - **Opus 5.5 is never routed at `max`.** Its top routed rung is `xhigh`: `max` spends far more
///   for no measurable gain, so the Max stop buys Opus at `xhigh` and a user who really wants
///   `max` picks it by hand. `opusNeverRoutesAtMax` enforces this.
/// - **Opus 5.5 at Balanced runs at `medium`** — almost as effective as `high` at a much lower
///   cost. Deep keeps `high`.
/// - **Opus 5.5 at `high` or above outclasses every Astra variant.** In any cell where Opus
///   runs at `high`, `xhigh` or `max` it outranks and outscores every Astra candidate in that
///   cell, whatever Astra's effort.
/// - **GPT-6 Astra** is the analytical specialist: it leads Light adversarial review, and is
///   the Codex lane's answer on the heavy analytical cells Opus leads.
/// - **GPT-6.1 Sol** is the mid-weight GPT workhorse and the only SKU with an `ultra` rung on a
///   ChatGPT Pro account (`ultraEligible`, applied at Max — see `route`).
/// - **Haiku 5.5 at `high`** (October 2026) leads the Quick stop outside `frontendImpl` and
///   `adversarialReview`, as the Claude lane's candidate there. The placement rests on the
///   independent numbers, not the launch table: on the Artificial Analysis Intelligence Index it
///   ties Luna at `max` (38 vs 38, $0.08 vs $0.07 per task) and clears Sonnet 5.5 at `low` (36,
///   $0.41) for a fifth of the price; it leads Luna on AA's Terminal-Bench 4.0 runs (32.8 vs
///   12.6) and on a deterministic hands-on suite (75% vs 64%), while Luna answered 2.3× faster.
///   It stops at Quick because past it the gap to Sonnet on agentic work (Terminal-Bench 32.8 vs
///   61.8) is the thing being bought, and it stays off `max`, where its first token takes minutes
///   and a task costs 13× Luna's (FrontierCode $1.33 vs $0.10).
/// - **GPT-6 Luna at `max`** sits inside the band behind Haiku on the Quick stop, and carries
///   the `quickFix` row from Light up.
/// - **Fable 5.2** survives in exactly one cell — `planning` at Max — where its long-horizon
///   synthesis is the thing being bought. It outranks Astra there; its T3 price is what lets
///   Astra win the in-band swap.
/// - **Grok 4.7** is a fallback lane only (`fallbackLanes`). It is ranked last in every cell
///   and is never eligible while an Anthropic, OpenAI or Google candidate in the cell is usable, so
///   neither its cheaper tier nor quota pace can swap it in ahead of them. It resolves only
///   for Grok-only or Grok-pinned accounts, or when the primary lanes are out of quota.
/// - **Sonnet 5.5** (September 2026) is the execution specialist: at or above Opus 5.5 on
///   agentic and terminal work (Terminal-Bench 70.6 vs 66.4) and level with it on professional
///   writing (GDPval-AA 1844 vs 1846), at half the price. It leads the Light stop on every row
///   that isn't a quick fix or a review, the Balanced stop on `backendImpl`, `debugging`,
///   `writing` and `general`, and `frontendImpl` through Deep. It trails Opus on hard reasoning,
///   long-context reconstruction and factual recall, so Opus keeps those cells. It is never
///   routed at `max`: past `xhigh` it spends more and scores lower (FrontierCode 52.1 at `xhigh`
///   vs 46.2 at `max`).
///
/// Every cell carries at least one candidate per routed lane, so a single-provider user
/// resolves inside its own row.
///
/// **Luna at `max`.** Every Luna candidate in the matrix sits at `max` effort. Luna's rungs are
/// close to free of one another in price, and its top rung measures well above its middle one,
/// so there is no cell where routing Luna below `max` buys anything. On the Quick stop it is the
/// in-band OpenAI partner that absorbs the cell when Claude is pressured; from Light up it keeps
/// the `quickFix` row, with Sonnet 5.5 inside the band as the Claude lane that absorbs those
/// cells when Codex is pressured.
///
/// **Frontend stays on Claude.** `frontendImpl` is the one row where the Claude lane leads at
/// every level, and it does so by more than `marginalCompetenceBand` — deliberately, so the
/// cost swap below cannot move it. UI judgement is what that row buys, Claude measures ahead of
/// both other lanes on it, and a cheaper near-tie is not a near-tie in practice there.
///
/// **Long-context pricing.** Past 272K input tokens the GPT-6 models bill long-context rates
/// (input ×2, output ×1.5); Opus 5.5 bills flat across its full 1M window. So on the cells that
/// exist to serve repository-scale work — `refactor` and `review` at the top, `debugging` and
/// `general` at Max — a GPT candidate has to be *clearly* ahead to be worth the surcharge, not
/// merely level with Opus. That is priced into the competence scores rather than modelled
/// separately.
///
/// **Competence and the swap decision.** Each candidate carries a `competence` score for its
/// cell, and the router uses it for one thing: deciding whether moving off the preferred
/// candidate is *free*. Rank still says what the cell wants; competence says what a swap
/// would cost. Within `marginalCompetenceBand` points the two are interchangeable, and the
/// choice falls to quota pace and price — so a provider consuming its allowance faster than
/// the period is passing sheds load onto a sustainable one, and an equivalent answer isn't
/// bought a cost tier too high. Outside the band the preferred candidate stands however
/// lopsided the quota picture is: that is the "significant
/// difference" case, where switching would be a downgrade rather than a rebalance.
///
/// `IntelligenceRoutingTests` enforces the invariants (tier monotonicity, per-model caps,
/// valid efforts for every connected set, and that no route lands outside the band).
public enum IntelligenceRouter {
    /// One ranked routing option: a SKU, its effort, how capable that pair is on this kind of
    /// work, and whether a ChatGPT Pro account upgrades the effort to Sol's `ultra` mode at
    /// Max level.
    public struct Candidate: Sendable, Equatable {
        public var sku: String
        public var effort: String
        /// How capable this (model, effort) pair is on this cell's kind of work, 0–100.
        /// **Comparable only within a cell**: it is the research table's read on this task,
        /// not a global model ranking, so the same SKU carries different numbers in different
        /// rows (Sonnet 5.5 is 75 on a Quick review and 91 on Balanced backend work). The router uses
        /// only *differences between candidates in one cell* — see `marginalCompetenceBand`.
        public var competence: Int
        public var ultraEligible: Bool

        public init(
            _ sku: String, _ effort: String, competence: Int, ultraEligible: Bool = false
        ) {
            self.sku = sku
            self.effort = effort
            self.competence = competence
            self.ultraEligible = ultraEligible
        }
    }

    /// How far apart two candidates in the same cell may be before swapping between them
    /// stops being free. Within this many competence points the router treats them as
    /// interchangeable and is allowed to pick on quota pace and cost instead; beyond it
    /// the matrix's preferred candidate stands no matter how lopsided the quota picture is.
    ///
    /// The band is symmetric on purpose. A *weaker* alternative is excluded because the task
    /// would suffer; a much *stronger* one is excluded because the cell already decided that
    /// extra capability isn't what this level buys — routing Light quick-fix work to Opus is
    /// as much a misroute as routing Max debugging to Luna, just in the expensive direction.
    public static let marginalCompetenceBand = 4

    /// Lanes the router only resolves to when no Anthropic, OpenAI or Google candidate in the cell is
    /// usable — an unconnected provider, a quota limit, a backend lock, or a pin. Their
    /// competence scores and cheaper tier never win a swap against a primary lane; they exist
    /// so a single-provider (or primary-exhausted) account still gets a route.
    public static let fallbackLanes: Set<BackendID> = [.grok]

    static func isFallbackLane(_ backend: BackendID?) -> Bool {
        backend.map { fallbackLanes.contains($0) } ?? false
    }

    /// Live quota posture applied on top of the purpose ranking. Reached provider-wide
    /// windows remove a whole lane; Claude model-family windows remove only that family so
    /// another Claude model can still be the nearest usable match. Before exhaustion, a
    /// window affects routing only when its consumed fraction is ahead of the elapsed fraction
    /// of the period. Providers on pace (and providers without period telemetry) are neutral.
    public struct Limits: Sendable, Equatable {
        /// When a quota window rolls over, paired with how long the window is. Together with
        /// `asOf`, these locate the snapshot within its period so utilization can be compared
        /// with elapsed time on the same 0...1 scale.
        public struct ResetHorizon: Sendable, Equatable {
            public var resetsAt: Date
            public var windowLength: TimeInterval

            public init(resetsAt: Date, windowLength: TimeInterval) {
                self.resetsAt = resetsAt
                self.windowLength = windowLength
            }
        }

        public var providers: Set<BackendID>
        public var models: Set<String>
        /// Percent consumed in each provider-wide quota window, normalized to 0...100.
        public var providerUtilization: [BackendID: Double]
        /// Percent consumed in a model-family quota window, normalized to 0...100.
        public var modelUtilization: [String: Double]
        /// When each provider-wide window rolls over, keyed like `providerUtilization`. When a
        /// provider has several windows this tracks whichever one is currently *binding* — the
        /// exhausted one first, otherwise the one with the least sustainable pace score (with
        /// raw utilization breaking ties).
        public var providerResets: [BackendID: ResetHorizon]
        /// When each model-family window rolls over, keyed like `modelUtilization`.
        public var modelResets: [String: ResetHorizon]
        /// Relative plan size metadata retained for callers and diagnostics. It deliberately
        /// does not affect quota pressure: utilization is paced within each plan's own period.
        public var planWeights: [BackendID: Double]
        /// When this snapshot was taken. Nil means the period's elapsed fraction is unknown,
        /// so sub-limit utilization cannot create quota pressure.
        public var asOf: Date?

        public init(
            providers: Set<BackendID> = [],
            models: Set<String> = [],
            providerUtilization: [BackendID: Double] = [:],
            modelUtilization: [String: Double] = [:],
            providerResets: [BackendID: ResetHorizon] = [:],
            modelResets: [String: ResetHorizon] = [:],
            planWeights: [BackendID: Double] = [:],
            asOf: Date? = nil
        ) {
            self.providers = providers
            self.models = models
            self.providerUtilization = providerUtilization.mapValues(Self.clampedUtilization)
            self.modelUtilization = modelUtilization.mapValues(Self.clampedUtilization)
            self.providerResets = providerResets
            self.modelResets = modelResets
            self.planWeights = planWeights
            self.asOf = asOf
        }

        /// Builds routing limits from live provider snapshots. Plan size is retained as account
        /// metadata but does not affect pressure: utilization is paced against its own period.
        public init(
            claudeUsage: SubscriptionUsage?, codexUsage: CodexUsage?,
            grokUsage: GrokUsage? = nil,
            antigravityUsage: AntigravityUsage? = nil,
            claudeRateLimit: RateLimit?, now: Date,
            claudePlan: SubscriptionPlan? = nil, codexPlan: SubscriptionPlan? = nil
        ) {
            var providers = Set<BackendID>()
            var models = Set<String>()
            var providerUtilization = [BackendID: Double]()
            var modelUtilization = [String: Double]()
            var providerResets = [BackendID: ResetHorizon]()
            var modelResets = [String: ResetHorizon]()
            let claudeWindows = [
                claudeUsage?.fiveHour, claudeUsage?.sevenDay,
                claudeUsage?.sevenDayFable,
                claudeUsage?.sevenDayOpus, claudeUsage?.sevenDaySonnet,
            ]
            let hasPreciseClaudeUsage = claudeWindows.contains { $0 != nil }
            func utilization(_ window: UsageWindow?) -> Double? {
                window.map { Self.clampedUtilization($0.utilization(at: now)) }
            }
            func reached(_ window: UsageWindow?) -> Bool {
                utilization(window).map { $0 >= 100 } ?? false
            }
            func horizon(_ window: UsageWindow?, length: TimeInterval) -> ResetHorizon? {
                window?.resetsAt.map { ResetHorizon(resetsAt: $0, windowLength: length) }
            }

            // Claude reports two provider-wide windows. The one furthest ahead of its own
            // period's sustainable pace is binding. Comparing raw percentages here would read
            // 60% consumed near the end of a week as scarcer than 50% consumed two hours into
            // a five-hour session, even though only the latter is on pace to run out early.
            let claudeProviderWindows: [(Double, ResetHorizon?)] = [
                utilization(claudeUsage?.fiveHour)
                    .map { ($0, horizon(claudeUsage?.fiveHour, length: Self.fiveHourWindow)) },
                utilization(claudeUsage?.sevenDay)
                    .map { ($0, horizon(claudeUsage?.sevenDay, length: Self.weeklyWindow)) },
            ].compactMap { $0 }
            if let binding = claudeProviderWindows.min(by: {
                let lhsReached = $0.0 >= 100
                let rhsReached = $1.0 >= 100
                if lhsReached != rhsReached { return lhsReached }
                let lhsScore = Self.pacingScore(
                    utilization: $0.0, horizon: $0.1, asOf: now)
                let rhsScore = Self.pacingScore(
                    utilization: $1.0, horizon: $1.1, asOf: now)
                if abs(lhsScore - rhsScore) > 0.000_001 { return lhsScore < rhsScore }
                return $0.0 > $1.0
            }) {
                providerUtilization[.claudeCode] = binding.0
                providerResets[.claudeCode] = binding.1
            }
            if let weekly = codexUsage?.weekly {
                providerUtilization[.codex] = Self.clampedUtilization(weekly.utilization(at: now))
                if let resetsAt = weekly.resetsAt {
                    providerResets[.codex] = ResetHorizon(
                        resetsAt: resetsAt,
                        windowLength: weekly.windowMinutes.map { TimeInterval($0) * 60 }
                            ?? Self.weeklyWindow)
                }
            }
            // Grok's allowance is a single credit pool per billing period; its peak (included
            // credits vs. the on-demand cap) is the provider-wide number, same as Codex's weekly.
            if let grokUsage {
                providerUtilization[.grok] = Self.clampedUtilization(max(
                    grokUsage.utilization(at: now), grokUsage.onDemandUtilization(at: now) ?? 0))
                let windowLength: TimeInterval? = switch grokUsage.cycle {
                case "weekly": Self.weeklyWindow
                case "monthly": Self.monthlyWindow
                default: nil
                }
                if let resetsAt = grokUsage.resetsAt, let windowLength {
                    providerResets[.grok] = ResetHorizon(
                        resetsAt: resetsAt, windowLength: windowLength)
                }
            }

            // Antigravity meters Gemini models with a Weekly and a Five Hour window, like Claude's
            // pair, so the binding one is chosen the same way: exhausted first, otherwise the one
            // furthest ahead of its own period's sustainable pace. The Claude-model windows agy
            // also reports are dropped by `AntigravityUsage.parse`; Nucleic runs Claude through
            // Claude Code.
            if let antigravityUsage {
                let windows: [(Double, ResetHorizon?)] = antigravityUsage.windows.map { window in
                    (Self.clampedUtilization(window.utilization),
                     window.resetsAt.map { ResetHorizon(resetsAt: $0, windowLength: window.windowLength) })
                }
                if let binding = windows.min(by: {
                    let lhsReached = $0.0 >= 100
                    let rhsReached = $1.0 >= 100
                    if lhsReached != rhsReached { return lhsReached }
                    let lhsScore = Self.pacingScore(utilization: $0.0, horizon: $0.1, asOf: now)
                    let rhsScore = Self.pacingScore(utilization: $1.0, horizon: $1.1, asOf: now)
                    if abs(lhsScore - rhsScore) > 0.000_001 { return lhsScore < rhsScore }
                    return $0.0 > $1.0
                }) {
                    providerUtilization[.antigravity] = binding.0
                    providerResets[.antigravity] = binding.1
                }
                // A model the plan doesn't include (Neon and Carbon need a paid plan) is a standing
                // exclusion, so the router falls to the nearest model this account can run.
                models.formUnion(antigravityUsage.unavailableModels.filter(IntelligenceRouter.routedModels.contains))
            }

            if reached(claudeUsage?.fiveHour) || reached(claudeUsage?.sevenDay) {
                providers.insert(.claudeCode)
            } else if !hasPreciseClaudeUsage,
                      claudeRateLimit?.status == "rejected",
                      claudeRateLimit?.resetsAt.map({ now < $0 }) ?? true {
                // The stream event is a coarse Claude-only fallback when the richer OAuth
                // snapshot is unavailable.
                providers.insert(.claudeCode)
            }
            if reached(claudeUsage?.sevenDayOpus) {
                models.formUnion(IntelligenceRouter.routedModels.filter { $0.hasPrefix("claude-opus") })
            }
            if reached(claudeUsage?.sevenDayFable) {
                models.formUnion(IntelligenceRouter.routedModels.filter { $0.hasPrefix("claude-fable") })
            }
            if reached(claudeUsage?.sevenDaySonnet) {
                models.formUnion(IntelligenceRouter.routedModels.filter { $0.hasPrefix("claude-sonnet") })
            }
            // Each model-family sub-limit is a weekly window; carry its own reset so a family
            // that refreshes tonight isn't treated like one that refreshes on Sunday.
            for (prefix, window) in [
                ("claude-opus", claudeUsage?.sevenDayOpus),
                ("claude-fable", claudeUsage?.sevenDayFable),
                ("claude-sonnet", claudeUsage?.sevenDaySonnet),
            ] {
                guard let familyUsage = utilization(window) else { continue }
                let familyHorizon = horizon(window, length: Self.weeklyWindow)
                for sku in IntelligenceRouter.routedModels where sku.hasPrefix(prefix) {
                    modelUtilization[sku] = familyUsage
                    modelResets[sku] = familyHorizon
                }
            }
            if providerUtilization[.codex] ?? 0 >= 100 {
                providers.insert(.codex)
            }
            if providerUtilization[.grok] ?? 0 >= 100 {
                providers.insert(.grok)
            }
            if providerUtilization[.antigravity] ?? 0 >= 100 {
                providers.insert(.antigravity)
            }
            var planWeights = [BackendID: Double]()
            planWeights[.claudeCode] = claudePlan?.weight
            planWeights[.codex] = codexPlan?.weight
            self.init(
                providers: providers,
                models: models,
                providerUtilization: providerUtilization,
                modelUtilization: modelUtilization,
                providerResets: providerResets,
                modelResets: modelResets,
                planWeights: planWeights,
                asOf: now)
        }

        public func contains(model sku: String) -> Bool {
            if models.contains(sku) || modelUtilization[sku] ?? 0 >= 100 { return true }
            guard let backend = BackendID.forModel(sku) else { return false }
            let normalized = backend == .codexExec ? BackendID.codex : backend
            return providers.contains(normalized)
                || providerUtilization[normalized] ?? 0 >= 100
        }

        /// Remaining quota capacity for a model, from 0 (exhausted) to 1 (unused). The most
        /// constrained applicable window wins. Nil means that provider reports no quantitative
        /// quota. This remains a literal gauge reading; routing uses the time-adjusted pace below.
        public func availableCapacity(forModel sku: String) -> Double? {
            guard let backend = BackendID.forModel(sku) else { return nil }
            let normalized = backend == .codexExec ? BackendID.codex : backend
            let utilization = [
                providerUtilization[normalized],
                modelUtilization[sku],
            ].compactMap { $0 }.max()
            return utilization.map { (100 - Self.clampedUtilization($0)) / 100 }
        }

        // MARK: Time-adjusted quota pressure

        static let fiveHourWindow: TimeInterval = 5 * 3600
        static let weeklyWindow: TimeInterval = 7 * 86_400
        static let monthlyWindow: TimeInterval = 30 * 86_400

        /// A normalized routing score for one quota window. `1` means the window is on pace
        /// (or cannot be timed); values below `1` mean it is projected to exhaust early. For
        /// example, 50% usage at 40% elapsed has a pace multiplier of 1.25 and a score of 0.8.
        /// Using the reciprocal keeps the score bounded while preserving the ordering when
        /// several providers are under pressure.
        private static func pacingScore(
            utilization: Double, horizon: ResetHorizon?, asOf: Date?
        ) -> Double {
            guard let horizon, let asOf, horizon.windowLength > 0 else { return 1 }
            let elapsed = min(max(
                1 - horizon.resetsAt.timeIntervalSince(asOf) / horizon.windowLength, 0), 1)
            let consumed = clampedUtilization(utilization) / 100
            guard consumed > elapsed, consumed > 0 else { return 1 }
            return elapsed / consumed
        }

        /// The quota term used to compare models. Provider-wide and model-family periods are
        /// evaluated independently and the most pressured applicable window wins. Missing
        /// timing telemetry is neutral: utilization alone is not evidence of pressure.
        func pacingScore(forModel sku: String) -> Double {
            guard let backend = BackendID.forModel(sku) else { return 1 }
            let normalized = backend == .codexExec ? BackendID.codex : backend
            return [
                providerUtilization[normalized].map {
                    Self.pacingScore(
                        utilization: $0, horizon: providerResets[normalized], asOf: asOf)
                },
                modelUtilization[sku].map {
                    Self.pacingScore(utilization: $0, horizon: modelResets[sku], asOf: asOf)
                },
            ].compactMap { $0 }.min() ?? 1
        }

        func isUnderPressure(forModel sku: String) -> Bool {
            pacingScore(forModel: sku) < 1 - 0.000_001
        }

        /// When the binding window for `sku` next frees capacity, if known — used to tell the
        /// user how long a hard exclusion will actually last.
        func nextReset(forModel sku: String) -> Date? {
            guard let backend = BackendID.forModel(sku) else { return nil }
            let normalized = backend == .codexExec ? BackendID.codex : backend
            return [providerResets[normalized], modelResets[sku]]
                .compactMap { $0?.resetsAt }
                .min()
        }

        private static func clampedUtilization(_ utilization: Double) -> Double {
            min(100, max(0, utilization))
        }
    }

    /// SKUs this route may not choose, and why — a caller-supplied constraint the matrix itself
    /// knows nothing about. Orchestra uses it to keep a supervisor's own model away from the
    /// workers it spawns; the router stays domain-neutral and just quotes `reason` back.
    ///
    /// Deliberately **soft**. Excluded candidates are filtered out of the tier walk exactly like
    /// quota-blocked ones, but if that leaves the route with nothing runnable the exclusion is
    /// dropped rather than the route: a constraint that would break the work is a preference the
    /// account can't afford, and the reason says so. Same shape as the pin, which is likewise
    /// bypassed when quota blocks every candidate on the pinned lane.
    public struct Exclusion: Sendable, Equatable {
        public var models: Set<String>
        /// Why these are off the table, in the routing reason's voice and reading after the SKU —
        /// e.g. "reserved for the supervisor".
        public var reason: String

        public init(models: Set<String>, reason: String) {
            self.models = models
            self.reason = reason
        }

        public init(model: String, reason: String) {
            self.init(models: [model], reason: reason)
        }
    }

    /// What the router decided and why — the composer passes `model`/`effort` straight into
    /// the existing start path (concrete strings; downstream plumbing unchanged), and the
    /// resolved chip + session routing note surface `reason`.
    public struct Resolution: Sendable, Equatable {
        public var model: String
        public var effort: String
        public var purpose: PromptPurpose
        public var level: IntelligenceLevel
        public var reason: String
        public var isAvailable: Bool
        /// The chosen candidate's `Candidate.competence`, or nil when the route fell through
        /// to the app default (which isn't a matrix candidate and has no cell to score in).
        public var competence: Int?

        public init(
            model: String, effort: String, purpose: PromptPurpose,
            level: IntelligenceLevel, reason: String, isAvailable: Bool = true,
            competence: Int? = nil
        ) {
            self.model = model
            self.effort = effort
            self.purpose = purpose
            self.level = level
            self.reason = reason
            self.isAvailable = isAvailable
            self.competence = competence
        }
    }

    /// Cost tiers for the "a misroute can never cross more than one tier" test invariant, and
    /// for the cost half of the in-band cost/benefit call: T0 haiku/luna · T1 sonnet/grok ·
    /// T2 opus-5-5/sol/astra · T3 fable. Unknown SKUs rank T2 so a future addition fails
    /// toward caution in the tests, not silently into the cheap bin.
    ///
    /// Astra is listed explicitly rather than left to the T2 default: it is the most expensive
    /// GPT SKU, and pinning it here documents that it is priced *with* Opus and Sol rather than
    /// with Fable, which is what keeps it swappable against Opus inside the band.
    ///
    /// Gemini 4 by its Gemini API list price (December 2026): Hydrogen ($1.50 / $7.50 per 1M
    /// tokens) is priced under Sonnet and sits with it in T1; Neon ($3 / $15) sits between Sonnet
    /// and Opus and is placed with Opus in T2, the conservative side; Carbon ($4 / $20) is Opus's
    /// price, T2.
    public static func costTier(of sku: String) -> Int {
        if sku.hasPrefix("claude-haiku") || sku == "gpt-6-luna" { return 0 }
        if sku.hasPrefix("claude-sonnet") || sku.hasPrefix("grok-") { return 1 }
        if sku == "gemini-4-hydrogen" { return 1 }
        if sku.hasPrefix("claude-fable") { return 3 }
        if sku == "gpt-6-astra" { return 2 }
        if sku == "gemini-4-neon" || sku == "gemini-4-carbon" { return 2 }
        return 2
    }

    /// The routing matrix. Per cell: ranked candidates, preferred lane first, each carrying
    /// the `competence` this (model, effort) pair shows on *this* kind of work. Claude lane uses
    /// haiku-5-5/sonnet-5-5/opus-5-5/fable-5.2; GPT lane uses luna/sol/astra; the Google lane
    /// (Antigravity) uses gemini-4-hydrogen/gemini-4-neon; the xAI lane is grok-4.7.
    ///
    /// **The Google lane (December 2026).** Gemini 4 joined as a primary lane: it takes part in
    /// the swap like Claude and Codex. Every Gemini score was placed by one rule, applied the same
    /// way in every cell (docs/research/GEMINI4_ROUTING_2026-12.md has the evidence and the
    /// per-cell arithmetic):
    /// - Anchor to the Claude and GPT candidates already in the cell, using evidence that
    ///   measures both sides the same way: Artificial Analysis's own runs (Intelligence Index per
    ///   effort level, Terminal-Bench 4.x, FrontierCode-AA, HLE-Diamond, Terminal-Bench-Science,
    ///   CritPt, AutomationBench-AA, GDP.pdf, AA-Briefcase, AA-Omniscience) and Arena's human
    ///   preference boards, the one source that ranks the routed GPT-6 Astra and GPT-6.1 Sol
    ///   alongside Gemini and Claude. Existing Claude/GPT scores are not re-litigated.
    /// - Vendor tables (Google's included) count only where independent data is silent, at
    ///   half weight. Developer sentiment moves a score by at most one point, and only for a
    ///   report repeated across sources (Neon: hallucinated values across tool calls and
    ///   regressions on bug hunts; Gemini 4: arithmetic slips on math-heavy work).
    /// - No credit for unverified claims. Nothing measures Gemini 4 on system architecture, so
    ///   `planning` gives it none.
    /// The outcome: Neon is a near-peer of Opus and Astra on the reasoning-heavy stops and is
    /// ranked first only where the independent data puts it first (`analysis`); Astra leads
    /// `mathScience`; Claude keeps `frontendImpl` (WebDev Arena) and `writing` (AA-Briefcase).
    /// Hydrogen is the lane's Quick and Light model. Carbon is offered in the picker but routed
    /// nowhere: Neon matches or beats it on most independent evals at a lower cost per task.
    ///
    /// The Quick-stop Haiku scores are the cell's old Sonnet-`low` score plus one (AA index 38 vs
    /// 36), or one over Luna where Luna had led Sonnet. Review is a tie: there is no independent
    /// review data for Haiku, so it leads there on matrix order alone.
    /// Every cell lists all three routed lanes; where the research ranking named only two, the
    /// missing lane's candidate is appended last as the fallback a single-provider account runs.
    /// Research notes inline where a cell is deliberately *not* the obvious escalation.
    ///
    /// Rank encodes purpose fit; competence encodes raw capability, and the two deliberately
    /// disagree in places (Grok sits last in every cell whatever its score, because it is a
    /// fallback lane and never takes part in the swap while a primary lane is usable). The router
    /// never reorders a cell by competence; it only uses competence to decide whether a *swap*
    /// is free.
    static let matrix: [PromptPurpose: [IntelligenceLevel: [Candidate]]] = [
        // Google lane: reasoning evidence only (AA index per level, HLE-Diamond, Arena Work index).
        // Nothing measures Gemini 4 on system architecture, so it gets no credit for it: Hydrogen
        // matches Haiku/Sonnet's cells on reasoning at a T1 price, Neon ties Opus at Balanced and
        // sits with Astra at Deep, and trails Fable at Max (Arena Work 1310 vs 1431).
        .planning: [
            .quick:    [.init("gemini-4-hydrogen", "medium", competence: 69), .init("claude-haiku-5-5", "high", competence: 68),   .init("gpt-6-luna", "max", competence: 65),          .init("grok-4.7", "low", competence: 62)],
            // Sonnet 5.5 takes the Light plan outright: near-Opus on the knowledge-work evals
            // (GDPval-AA 1844 vs 1846) and clear of Luna by more than the band. From Balanced up
            // the row is hard reasoning, where Opus still leads it (HLE 67.7 vs 64.5).
            .light:    [.init("claude-sonnet-5-5", "medium", competence: 78), .init("gemini-4-hydrogen", "high", competence: 78),  .init("gpt-6-luna", "max", competence: 72),         .init("grok-4.7", "medium", competence: 70)],
            .balanced: [.init("claude-opus-5-5", "medium", competence: 88),  .init("gemini-4-neon", "medium", competence: 88),    .init("gpt-6-astra", "medium", competence: 87),      .init("gpt-6.1-sol", "high", competence: 83),         .init("grok-4.7", "high", competence: 78)],
            .deep:     [.init("claude-opus-5-5", "high", competence: 95),    .init("gpt-6-astra", "high", competence: 94),        .init("gemini-4-neon", "high", competence: 94),      .init("gpt-6.1-sol", "xhigh", competence: 88),        .init("grok-4.7", "high", competence: 82)],
            // The one surviving Fable cell: long-horizon synthesis at the top of the planning row
            // is the single thing it still leads the Claude lane on, and it outranks Astra here. The
            // two sit inside the band, though, and Fable's T3 price hands Astra the swap on a fresh
            // connected account — so Fable is what a Claude-pinned account, or a pressured Codex
            // window, gets.
            .max:      [.init("claude-fable-5-2", "max", competence: 99),    .init("gpt-6-astra", "max", competence: 97),         .init("gemini-4-neon", "xhigh", competence: 95),     .init("grok-4.7", "high", competence: 84)],
        ],
        // Sonnet 5.5's home row: agentic execution is where it matches or beats Opus 5.5
        // (Terminal-Bench 70.6 vs 66.4, AutomationBench 44.7 vs 42.5) at half the price, so it
        // carries Light and Balanced. Deep and Max stay on Opus, which still leads the hard end
        // (SWE-Bench Pro 89.9 vs 81.3, FrontierCode 54.4 vs 52.1).
        // Google lane: agentic-coding evidence. Neon leads Terminal-Bench 4.1 (65.2 vs Opus 59.1),
        // Opus leads FrontierCode-AA (46.9 vs 44.4) and Arena's agent coding index (1381 vs 1317);
        // Neon carries the one-point sentiment penalty for repeated reports of values hallucinated
        // across tool calls. Hydrogen trails Sonnet on terminal work (TB 4.1 55.1 vs 65.2; Vibe
        // Code Bench 87.8 vs 92.4), so it sits inside the band behind Sonnet, not ahead of it.
        .backendImpl: [
            .quick:    [.init("gemini-4-hydrogen", "medium", competence: 79), .init("claude-haiku-5-5", "high", competence: 78),   .init("gpt-6-luna", "max", competence: 75),          .init("grok-4.7", "low", competence: 70)],
            .light:    [.init("claude-sonnet-5-5", "medium", competence: 87), .init("gemini-4-hydrogen", "high", competence: 85),  .init("gpt-6-luna", "max", competence: 82),         .init("gpt-6.1-sol", "low", competence: 80),          .init("grok-4.7", "medium", competence: 78)],
            .balanced: [.init("claude-sonnet-5-5", "high", competence: 91),  .init("gemini-4-neon", "medium", competence: 90),    .init("gpt-6.1-sol", "medium", competence: 87),        .init("grok-4.7", "high", competence: 84)],
            .deep:     [.init("claude-opus-5-5", "high", competence: 95),    .init("gemini-4-neon", "high", competence: 94),      .init("gpt-6-astra", "high", competence: 93),        .init("gpt-6.1-sol", "xhigh", competence: 90),        .init("grok-4.7", "high", competence: 85)],
            .max:      [.init("claude-opus-5-5", "xhigh", competence: 98),   .init("gpt-6-astra", "max", competence: 96),         .init("gemini-4-neon", "xhigh", competence: 96),     .init("gpt-6.1-sol", "max", competence: 92, ultraEligible: true), .init("grok-4.7", "high", competence: 86)],
        ],
        // The one row where the Claude lane leads at every level, and by more than the swap band
        // at each of them. UI work is what Claude measures furthest ahead on, and a near-tie on a
        // cheaper lane is not a near-tie in the rendered result — so the gap is held at ≥5 on
        // purpose, to put this row out of reach of the cost swap rather than merely ahead on rank.
        // Sonnet 5.5 carries it through Deep at `xhigh` — a few points under Opus on CursorBench
        // (53.1 at xhigh vs 57.8) at half the price — and Opus keeps Max.
        // Google lane: anchored to the GPT candidates through WebDev Arena, the board that ranks
        // both — Neon and Carbon 1759 vs GPT-6 Astra 1763 and GPT-6.1 Sol 1747; Hydrogen 1701. That
        // puts Gemini level with the GPT lane here, and the Claude lead (WebDev 1818 / 1772) stands.
        .frontendImpl: [
            .quick:    [.init("claude-sonnet-5-5", "medium", competence: 80), .init("gemini-4-hydrogen", "medium", competence: 73), .init("gpt-6-luna", "max", competence: 70),         .init("grok-4.7", "low", competence: 65)],
            .light:    [.init("claude-sonnet-5-5", "high", competence: 88),  .init("gemini-4-hydrogen", "high", competence: 79),   .init("gpt-6-luna", "max", competence: 76),          .init("grok-4.7", "medium", competence: 74)],
            .balanced: [.init("claude-sonnet-5-5", "high", competence: 93),  .init("gemini-4-neon", "medium", competence: 86),    .init("gpt-6.1-sol", "medium", competence: 84),        .init("grok-4.7", "high", competence: 81)],
            .deep:     [.init("claude-sonnet-5-5", "xhigh", competence: 95), .init("gpt-6-astra", "high", competence: 90),        .init("gemini-4-neon", "high", competence: 90),      .init("gpt-6.1-sol", "xhigh", competence: 89),        .init("grok-4.7", "high", competence: 84)],
            .max:      [.init("claude-opus-5-5", "xhigh", competence: 99),   .init("gpt-6-astra", "max", competence: 94),         .init("gemini-4-neon", "xhigh", competence: 94),     .init("gpt-6.1-sol", "max", competence: 91, ultraEligible: true), .init("grok-4.7", "high", competence: 86)],
        ],
        // A contained fix is the one ask where a T0 price buys an equivalent answer, so the row
        // never leaves the cheap models' band. Haiku 5.5 takes the Quick stop with Luna in band;
        // from Light up Luna leads, with Sonnet 5.5 — the strongest Claude model on well-scoped
        // fixes — inside the band to absorb the row when Codex is pressured.
        // Google lane: Hydrogen at `medium` throughout — between Sonnet and the T0 pair on contained
        // fixes, and ranked behind the T0 models because this row's whole point is the cheap band.
        .quickFix: [
            .quick:    [.init("claude-haiku-5-5", "high", competence: 81),   .init("gpt-6-luna", "max", competence: 80),          .init("gemini-4-hydrogen", "medium", competence: 82), .init("grok-4.7", "low", competence: 75)],
            .light:    [.init("gpt-6-luna", "max", competence: 85),          .init("claude-sonnet-5-5", "medium", competence: 87), .init("gemini-4-hydrogen", "medium", competence: 86), .init("grok-4.7", "medium", competence: 82)],
            // Balanced, Deep and Max are the same cell. Past Balanced a quick fix wants care, not
            // scope: more model would only invite the out-of-scope refactor that is the measured
            // past-peak failure mode on this row.
            .balanced: [.init("gpt-6-luna", "max", competence: 88),          .init("gpt-6.1-sol", "low", competence: 85),           .init("claude-sonnet-5-5", "medium", competence: 90), .init("gemini-4-hydrogen", "medium", competence: 89), .init("grok-4.7", "high", competence: 83)],
            .deep:     [.init("gpt-6-luna", "max", competence: 88),          .init("gpt-6.1-sol", "low", competence: 85),           .init("claude-sonnet-5-5", "medium", competence: 90), .init("gemini-4-hydrogen", "medium", competence: 89), .init("grok-4.7", "high", competence: 83)],
            .max:      [.init("gpt-6-luna", "max", competence: 88),          .init("gpt-6.1-sol", "low", competence: 85),           .init("claude-sonnet-5-5", "medium", competence: 90), .init("gemini-4-hydrogen", "medium", competence: 89), .init("grok-4.7", "high", competence: 83)],
        ],
        // Google lane: the backend row's agentic-coding placement plus one point, at half weight,
        // for long-context retrieval — Google's own GraphWalks table (256K–1M: Neon 95.2, Opus 66.8,
        // Astra 71.8) is the only measurement there, so it counts as vendor evidence, not proof.
        .refactor: [
            .quick:    [.init("claude-haiku-5-5", "high", competence: 80),   .init("gemini-4-hydrogen", "medium", competence: 80), .init("gpt-6-luna", "max", competence: 78),          .init("grok-4.7", "medium", competence: 75)],
            // A scoped Light refactor is execution work Sonnet 5.5 leads. From Balanced up the row
            // turns on sustained judgement across a large codebase — Sonnet's weakest area
            // (ProgramBench long-context reconstruction 79.7 vs Opus's 91.2) — so Opus takes over.
            .light:    [.init("claude-sonnet-5-5", "medium", competence: 87), .init("gemini-4-hydrogen", "high", competence: 85),  .init("gpt-6.1-sol", "low", competence: 84),          .init("gpt-6-luna", "max", competence: 82),         .init("grok-4.7", "high", competence: 80)],
            .balanced: [.init("claude-opus-5-5", "medium", competence: 92),  .init("gemini-4-neon", "medium", competence: 92),    .init("gpt-6.1-sol", "medium", competence: 88),        .init("grok-4.7", "high", competence: 85)],
            .deep:     [.init("claude-opus-5-5", "high", competence: 96),    .init("gemini-4-neon", "high", competence: 95),      .init("gpt-6-astra", "high", competence: 94),        .init("gpt-6.1-sol", "xhigh", competence: 90),        .init("grok-4.7", "high", competence: 86)],
            // Repository-scale refactoring is the archetypal long-context ask, and the one where
            // Opus's flat pricing across its 1M window is worth the most: Astra is two points back
            // *and* billing long-context rates on every token past 272K.
            .max:      [.init("claude-opus-5-5", "xhigh", competence: 99),   .init("gpt-6-astra", "max", competence: 97),         .init("gemini-4-neon", "xhigh", competence: 97),     .init("grok-4.7", "high", competence: 88)],
        ],
        // Reproduce-and-fix is terminal work, where Sonnet 5.5 measures at or above Opus, so it
        // carries Light and Balanced. Deep and Max are the hypothesis-heavy end, which Opus keeps.
        // Google lane: the backend row's placement, with the Neon sentiment point applied for the
        // repeated reports of regressions introduced while hunting bugs.
        .debugging: [
            .quick:    [.init("claude-haiku-5-5", "high", competence: 81),   .init("gemini-4-hydrogen", "medium", competence: 81), .init("gpt-6-luna", "max", competence: 79),          .init("grok-4.7", "medium", competence: 77)],
            .light:    [.init("claude-sonnet-5-5", "medium", competence: 87), .init("gpt-6.1-sol", "medium", competence: 85),       .init("gemini-4-hydrogen", "high", competence: 85),  .init("grok-4.7", "high", competence: 82)],
            .balanced: [.init("claude-sonnet-5-5", "high", competence: 92),  .init("gpt-6-astra", "medium", competence: 90),      .init("gemini-4-neon", "medium", competence: 89),    .init("gpt-6.1-sol", "high", competence: 87),         .init("grok-4.7", "high", competence: 85)],
            .deep:     [.init("claude-opus-5-5", "high", competence: 95),    .init("gpt-6-astra", "high", competence: 94),        .init("gemini-4-neon", "high", competence: 94),      .init("gpt-6.1-sol", "xhigh", competence: 90),        .init("grok-4.7", "high", competence: 87)],
            .max:      [.init("claude-opus-5-5", "xhigh", competence: 99),   .init("gpt-6-astra", "max", competence: 97),         .init("gemini-4-neon", "xhigh", competence: 96),     .init("gpt-6.1-sol", "max", competence: 93, ultraEligible: true), .init("grok-4.7", "high", competence: 89)],
        ],
        // No independent code-review numbers for Sonnet 5.5 yet, so it only replaces Sonnet 5 as
        // the light-stop Claude lane here; Opus keeps Balanced and up. Haiku 5.5 has none either,
        // so it ties Luna at Quick rather than claiming an edge.
        // Google lane: still no independent code-review data for anyone, so Gemini is placed from
        // factual recall (AA-Omniscience accuracy: Neon 60.5, Sol 61.6, Opus 65.5) against its far
        // lower hallucination rate (non-hallucination 85.6 vs Opus 49.7, Sol 44.6). The two pull in
        // opposite directions for explaining code; they net out level with Opus, a point under Sol.
        .review: [
            .quick:    [.init("claude-haiku-5-5", "high", competence: 76),   .init("gpt-6-luna", "max", competence: 76),          .init("gemini-4-hydrogen", "medium", competence: 76), .init("grok-4.7", "low", competence: 72)],
            .light:    [.init("gpt-6.1-sol", "low", competence: 82),           .init("gpt-6-luna", "max", competence: 80),          .init("claude-sonnet-5-5", "medium", competence: 81), .init("gemini-4-hydrogen", "high", competence: 81), .init("grok-4.7", "medium", competence: 78)],
            .balanced: [.init("gpt-6.1-sol", "medium", competence: 88),        .init("gemini-4-neon", "medium", competence: 87),    .init("claude-opus-5-5", "medium", competence: 85),  .init("grok-4.7", "high", competence: 86)],
            .deep:     [.init("gpt-6.1-sol", "xhigh", competence: 92),         .init("claude-opus-5-5", "high", competence: 91),    .init("gemini-4-neon", "high", competence: 91),      .init("grok-4.7", "xhigh", competence: 89)],
            // Reviewing a whole repository is the other place Opus's flat long-context pricing
            // pays for itself outright.
            .max:      [.init("claude-opus-5-5", "xhigh", competence: 96),   .init("gemini-4-neon", "xhigh", competence: 95),     .init("gpt-6.1-sol", "max", competence: 94, ultraEligible: true), .init("grok-4.7", "max", competence: 91)],
        ],
        // The one row that does not cheapen at the low stops. Everywhere else the slider buys a
        // smaller model for a smaller ask; here the ask is "find what's wrong with this", and a
        // model that isn't strong enough to see the flaw doesn't return a cheaper answer — it
        // returns "looks fine", which is worse than no review at all. So the row is the strongest
        // analytical lane at every stop and the level buys reasoning depth on it. Astra leads at
        // Light; from Balanced up Opus leads (at `medium` on Balanced, then `xhigh`),
        // with Astra as the Codex lane's answer. Grok stays the tertiary lane.
        // Google lane: Neon at every stop (the row's rule: the strongest analytical model per
        // lane, with the level buying depth). Level with Astra on HLE-Diamond (71.3 vs 72.2) but well
        // behind on CritPt (60.5 vs Astra 71.5, Opus 68.0), and carrying the sentiment point for
        // regressions introduced on bug hunts — so it sits behind Opus and Astra at every stop.
        .adversarialReview: [
            .quick:    [.init("gpt-6.1-sol", "medium", competence: 80),        .init("gemini-4-neon", "medium", competence: 80),    .init("claude-opus-5-5", "low", competence: 78),     .init("grok-4.7", "medium", competence: 75)],
            .light:    [.init("gpt-6-astra", "low", competence: 88),         .init("gemini-4-neon", "medium", competence: 87),    .init("claude-opus-5-5", "medium", competence: 85),  .init("gpt-6.1-sol", "high", competence: 82),         .init("grok-4.7", "high", competence: 80)],
            .balanced: [.init("claude-opus-5-5", "medium", competence: 93),  .init("gpt-6-astra", "medium", competence: 93),      .init("gemini-4-neon", "medium", competence: 91),    .init("gpt-6.1-sol", "xhigh", competence: 87),        .init("grok-4.7", "high", competence: 83)],
            .deep:     [.init("claude-opus-5-5", "xhigh", competence: 98),   .init("gpt-6-astra", "high", competence: 97),        .init("gemini-4-neon", "xhigh", competence: 95),     .init("gpt-6.1-sol", "max", competence: 91),          .init("grok-4.7", "xhigh", competence: 86)],
            .max:      [.init("claude-opus-5-5", "xhigh", competence: 99),   .init("gpt-6-astra", "max", competence: 97),         .init("gemini-4-neon", "xhigh", competence: 96),     .init("gpt-6.1-sol", "max", competence: 92, ultraEligible: true), .init("grok-4.7", "max", competence: 89)],
        ],
        // Sonnet 5.5 matches Opus on professional-writing Elo (GDPval-AA 1844 vs 1846,
        // AA-Briefcase 1811 vs 1822), so it carries Light and Balanced. Opus keeps Deep and Max,
        // where the writing leans on factual recall — Sonnet's weak spot (AA-Omniscience 32 vs 46).
        // Google lane: AA-Briefcase (professional documents, Elo) puts Neon 1697 under Sonnet 1810
        // and Opus 1794 but over Astra 1641 and Sol 1611; Text Arena (open chat) has Neon level with
        // Opus (1512 vs 1507). Net: Gemini between the Claude and GPT lanes, Claude still leading.
        .writing: [
            .quick:    [.init("claude-haiku-5-5", "high", competence: 73),   .init("gemini-4-hydrogen", "medium", competence: 71), .init("gpt-6-luna", "max", competence: 70),          .init("grok-4.7", "low", competence: 68)],
            .light:    [.init("claude-sonnet-5-5", "medium", competence: 82), .init("gemini-4-hydrogen", "high", competence: 78),  .init("gpt-6-luna", "max", competence: 77),         .init("grok-4.7", "medium", competence: 75)],
            .balanced: [.init("claude-sonnet-5-5", "high", competence: 91),  .init("gemini-4-neon", "medium", competence: 87),    .init("gpt-6.1-sol", "medium", competence: 84),        .init("grok-4.7", "high", competence: 86)],
            .deep:     [.init("claude-opus-5-5", "high", competence: 95),    .init("gemini-4-neon", "high", competence: 92),      .init("gpt-6.1-sol", "high", competence: 88),          .init("grok-4.7", "xhigh", competence: 91)],
            .max:      [.init("claude-opus-5-5", "xhigh", competence: 98),   .init("gemini-4-neon", "xhigh", competence: 94),     .init("gpt-6-astra", "max", competence: 92),         .init("grok-4.7", "max", competence: 94)],
        ],
        // The conservative row every failed classification lands on, so "we couldn't tell" can
        // never mean a specialist at max or a light model on a hard task. Sonnet 5.5 is the safest
        // all-rounder at the middle stops (Artificial Analysis Intelligence Index 56, two under
        // Opus 5.5 and eight over Sol).
        // Google lane: Arena's agent index (human preference on real agent work; the only board with
        // all three primary lanes' routed models) is the anchor — Neon 1314 vs Opus 1348, Astra
        // 1282, Sonnet 1281, Opus at high 1276; Hydrogen 1262 vs Sol 1238 — with the AA index per
        // level as the reasoning check and the Neon sentiment point applied.
        .general: [
            .quick:    [.init("claude-haiku-5-5", "high", competence: 77),   .init("gemini-4-hydrogen", "medium", competence: 77), .init("gpt-6-luna", "max", competence: 75),          .init("grok-4.7", "low", competence: 70)],
            .light:    [.init("claude-sonnet-5-5", "medium", competence: 87), .init("gemini-4-hydrogen", "high", competence: 85),  .init("gpt-6-luna", "max", competence: 82),         .init("gpt-6.1-sol", "low", competence: 76),          .init("grok-4.7", "medium", competence: 78)],
            .balanced: [.init("claude-sonnet-5-5", "high", competence: 90),  .init("gemini-4-neon", "medium", competence: 89),    .init("gpt-6.1-sol", "medium", competence: 87),        .init("grok-4.7", "high", competence: 84)],
            .deep:     [.init("claude-opus-5-5", "high", competence: 93),    .init("gemini-4-neon", "high", competence: 93),      .init("gpt-6-astra", "high", competence: 92),        .init("gpt-6.1-sol", "high", competence: 89),         .init("grok-4.7", "high", competence: 87)],
            .max:      [.init("claude-opus-5-5", "xhigh", competence: 97),   .init("gpt-6-astra", "max", competence: 96),         .init("gemini-4-neon", "xhigh", competence: 95),     .init("grok-4.7", "high", competence: 89)],
        ],
        // Data and document analysis (December 2026). The independent evidence (AA's own runs):
        //   AutomationBench-AA: Neon 79.3, Carbon 77.8, Astra 77.2, Hydrogen 76.1, Sonnet 71.8,
        //     Sol 71.3, Opus 69.5
        //   GDP.pdf:            Sol 30.0, Astra 29.8, Carbon 28.4, Neon 28.0, Hydrogen 27.6,
        //     Opus 26.2, Sonnet 25.8 (a tight spread)
        //   AA-Omniscience accuracy: Astra 68.6, Opus 65.5, Sol 61.6, Neon 60.5, Carbon 58.3,
        //     Sonnet 51.5, Hydrogen 50.5; non-hallucination: Hydrogen 91.5, Carbon 88.6,
        //     Neon 85.6, Sonnet 56.7, Opus 49.7, Sol 44.6, Astra 40.9
        //   Arena Work index (human preference): Fable 1431, Opus 1318, Neon 1310
        // Neon leads the automation eval and is far less prone to inventing an answer, Astra leads
        // recall and documents, Opus leads human preference but trails the automation eval. So
        // Neon ranks first here by a point over Astra; this is the one row where independent data
        // puts the Google lane first. Opus at `high` and above scores *under* Astra here, an
        // explicit, evidence-backed exception to the matrix-wide Opus-over-Astra rule.
        .analysis: [
            .quick:    [.init("gemini-4-hydrogen", "medium", competence: 72), .init("claude-haiku-5-5", "high", competence: 70),   .init("gpt-6-luna", "max", competence: 67),          .init("grok-4.7", "low", competence: 64)],
            .light:    [.init("gemini-4-hydrogen", "high", competence: 82),  .init("gpt-6.1-sol", "low", competence: 79),           .init("claude-sonnet-5-5", "medium", competence: 78), .init("grok-4.7", "medium", competence: 74)],
            .balanced: [.init("gemini-4-neon", "medium", competence: 90),    .init("gpt-6-astra", "medium", competence: 89),      .init("claude-opus-5-5", "medium", competence: 87),  .init("gpt-6.1-sol", "medium", competence: 86),        .init("grok-4.7", "high", competence: 82)],
            .deep:     [.init("gemini-4-neon", "high", competence: 94),      .init("gpt-6-astra", "high", competence: 93),        .init("claude-opus-5-5", "high", competence: 92),    .init("gpt-6.1-sol", "xhigh", competence: 89),        .init("grok-4.7", "high", competence: 85)],
            .max:      [.init("gemini-4-neon", "xhigh", competence: 97),     .init("gpt-6-astra", "max", competence: 96),         .init("claude-opus-5-5", "xhigh", competence: 95),   .init("gpt-6.1-sol", "max", competence: 92, ultraEligible: true), .init("grok-4.7", "high", competence: 86)],
        ],
        // Math and science reasoning (December 2026). The independent evidence (AA's own runs):
        //   HLE-Diamond:            Astra 72.2, Neon 71.3, Carbon 69.1, Opus 67.9, Sol 64.0,
        //     Hydrogen 58.8, Sonnet 53.3
        //   Terminal-Bench-Science: Astra 78.1, Neon 70.0, Sol 67.6, Carbon 64.8, Opus 59.0,
        //     Sonnet 53.3, Hydrogen 49.5
        //   CritPt v2 (hard):       Astra 71.5, Carbon 69.0, Opus 68.0, Hydrogen 66.0, Sol 62.5,
        //     Neon 60.5, Sonnet 59.0
        // Astra leads all three, so the Codex lane ranks first from Light up; Neon is second (minus
        // the sentiment point for arithmetic slips on math-heavy work); Opus third, ahead of Sol.
        // Sonnet's science numbers are the weakest of the primary models, so the Claude lane's
        // Light stop sits outside Astra's band. Opus under Astra is the same evidence-backed
        // exception as in `analysis`.
        .mathScience: [
            .quick:    [.init("gemini-4-hydrogen", "medium", competence: 72), .init("claude-haiku-5-5", "high", competence: 69),   .init("gpt-6-luna", "max", competence: 67),          .init("grok-4.7", "low", competence: 64)],
            .light:    [.init("gpt-6-astra", "low", competence: 84),         .init("gemini-4-hydrogen", "high", competence: 82),  .init("claude-sonnet-5-5", "medium", competence: 74), .init("grok-4.7", "medium", competence: 72)],
            .balanced: [.init("gpt-6-astra", "medium", competence: 91),      .init("gemini-4-neon", "medium", competence: 89),    .init("claude-opus-5-5", "medium", competence: 86),  .init("gpt-6.1-sol", "high", competence: 86),         .init("grok-4.7", "high", competence: 80)],
            .deep:     [.init("gpt-6-astra", "high", competence: 95),        .init("gemini-4-neon", "high", competence: 92),      .init("claude-opus-5-5", "high", competence: 90),    .init("gpt-6.1-sol", "xhigh", competence: 89),        .init("grok-4.7", "high", competence: 83)],
            .max:      [.init("gpt-6-astra", "max", competence: 98),         .init("gemini-4-neon", "xhigh", competence: 95),     .init("claude-opus-5-5", "xhigh", competence: 93),   .init("gpt-6.1-sol", "max", competence: 91, ultraEligible: true), .init("grok-4.7", "high", competence: 85)],
        ],
    ]

    /// Every SKU the matrix can produce. Kept derived from the matrix so quota-family
    /// exclusions automatically cover new cells without a second catalog to maintain. Stored,
    /// because the matrix is: `Limits.init` reads it four times per build.
    static let routedModels: Set<String> =
        Set(matrix.values.flatMap { $0.values }.flatMap { $0 }.map(\.sku))

    private static let routedBackendLanes = Set(routedModels.compactMap { sku -> BackendID? in
        guard let backend = BackendID.forModel(sku) else { return nil }
        return backend == .codexExec ? .codex : backend
    })

    /// Whether an open chat on `backend` can keep using the Intelligence rail. This is derived
    /// from the routing matrix rather than the backend's general reasoning capability: Grok is
    /// an auto-reasoning ACP backend for `grok-build`, but its `grok-4.7` lane is still present in
    /// every matrix cell. `codexExec` shares Codex's model lane.
    public static func supportsInSessionRouting(on backend: BackendID) -> Bool {
        let normalized = backend == .codexExec ? BackendID.codex : backend
        return routedBackendLanes.contains(normalized)
    }

    /// The requested cell is the primary ranking. If quota removes all of its usable
    /// candidates, walk lower levels of the same purpose from nearest to cheapest before
    /// considering higher levels. This preserves the user budget whenever possible while
    /// still providing a same-purpose match for a single-provider account.
    ///
    /// Each level stays its own group rather than being flattened, because the cost/benefit
    /// swap below must only ever choose *within one cell*. Flattened, "prefer the cheaper
    /// in-band candidate" would happily reach down into the Deep row's leftovers while
    /// resolving Max and silently undo the slider — the tiers keep a fallback a fallback.
    private static func candidateTiers(
        purpose: PromptPurpose, level: IntelligenceLevel
    ) -> [[Candidate]] {
        let row = matrix[purpose] ?? matrix[.general] ?? [:]
        let lower = IntelligenceLevel.allCases
            .filter { $0 <= level }
            .sorted { $0.rawValue > $1.rawValue }
        let higher = IntelligenceLevel.allCases
            .filter { $0 > level }
            .sorted { $0.rawValue < $1.rawValue }
        var seen = Set<String>()
        return (lower + higher)
            .map { (row[$0] ?? []).filter { seen.insert($0.sku).inserted } }
            .filter { !$0.isEmpty }
    }

    /// One-line research rationale per model family, composed into `Resolution.reason` so
    /// the chip tooltip explains *why* this model, not just which.
    static func rationale(for sku: String, effort: String) -> String {
        if sku.hasPrefix("claude-fable") {
            return "long-horizon specialist — worth its cost on genuinely complex work"
        }
        if sku.hasPrefix("claude-opus-5-5") {
            return effort == "xhigh"
                ? "flagship reasoning, and the only lane that bills flat across a 1M window"
                : "consensus quality pick, strong from its medium effort up"
        }
        if sku == "gpt-6-astra" {
            return "the analytical specialist — hardest to fool on adversarial work"
        }
        if sku == "gpt-6.1-sol" { return "the GPT lane's implementation workhorse" }
        if sku == "gpt-6-luna" {
            return "outreasons the mid tier at its top rung, for a fraction of the cost"
        }
        if sku.hasPrefix("claude-sonnet") {
            return "near-Opus agentic execution at half the price"
        }
        if sku == "claude-haiku-5-5" {
            return "matches Luna at its top rung, for a fraction of Sonnet's cost"
        }
        if sku.hasPrefix("claude-haiku") { return "light model — plenty for prose and lookups" }
        if sku == "gemini-4-neon" {
            return effort == "xhigh"
                ? "Google's frontier model at its top thinking level, least prone to inventing answers"
                : "near-Opus reasoning that rarely invents an answer, via Antigravity"
        }
        if sku == "gemini-4-hydrogen" {
            return "Google's fast tier — strong reasoning per credit, via Antigravity"
        }
        if sku == "gemini-4-carbon" { return "Google's long-context frontier model, via Antigravity" }
        if sku.hasPrefix("grok-") {
            return effort == "low"
                ? "leads pass-at-one on contained fixes, at the best tokens-per-second"
                : "xAI lane — routed only as a fallback behind Anthropic, OpenAI and Google"
        }
        return "closest available match"
    }

    /// The candidates in `cell` that are interchangeable with its preferred (first) entry:
    /// those within `marginalCompetenceBand` points of it, in either direction. Everything
    /// outside the band is off the table — no amount of quota pressure or cost saving buys a
    /// materially worse model, and no cheap-lane exhaustion promotes work to a materially
    /// heavier one. The preferred candidate is always in its own band.
    static func interchangeable(within cell: [Candidate]) -> [Candidate] {
        guard let preferred = cell.first else { return [] }
        return cell.filter {
            abs($0.competence - preferred.competence) <= marginalCompetenceBand
        }
    }

    /// The cost/benefit call *among candidates already judged interchangeable*. Because the
    /// band has already established that quality is not in play, this scores the two things
    /// that are: sustainable quota pace (so only a provider projected to exhaust before its
    /// reset sheds load) and cost tier (so an equivalent answer is not bought at a higher
    /// price). The residual competence edge only breaks what those leave tied — inside a
    /// 4-point band it is worth a fraction of a lopsided quota picture, which is what makes
    /// this a rebalance rather than a re-ranking. All three terms stay normalized 0...1 so the
    /// weights below mean what they say.
    private static func balanceScore(
        for candidate: Candidate, preferred: Candidate, limits: Limits
    ) -> Double {
        let quotaPace = limits.pacingScore(forModel: candidate.sku)
        let costSaving = 1 - (Double(costTier(of: candidate.sku)) / 3)
        // Map the ±band window onto 0...1, so the preferred candidate sits at 0.5 and a
        // candidate at either edge of the band sits at 0 or 1.
        let span = Double(marginalCompetenceBand * 2)
        let edge = min(
            1,
            max(
                0,
                (Double(candidate.competence - preferred.competence) + Double(marginalCompetenceBand))
                    / span))
        return (quotaPace * 0.50) + (costSaving * 0.30) + (edge * 0.20)
    }

    /// Pick the (model, effort) for `purpose` at `level`.
    ///
    /// - `connected`: backends the user can actually run (`ProviderAvailability`).
    /// - `pinned`: the providers the user allows in Settings (empty = any connected provider).
    ///   The restriction is strict while any allowed provider has something to run, and is
    ///   temporarily bypassed only when quota (or an exclusion) blocks every candidate on all
    ///   of them.
    /// - `backendLock`: in-session routing. The fixed backend cannot be bypassed, but a
    ///   model-family limit may choose the nearest model on that same backend.
    /// - `degraded`: active provider incidents are demoted, never eliminated.
    /// - `limits`: reached provider or model-family quota windows are hard exclusions.
    /// - `excluding`: SKUs the caller reserves elsewhere — soft, and bypassed rather than
    ///   allowed to leave the route with nothing (see ``Exclusion``).
    /// - `fallback`: the resolved app default used when routing has no catalog candidate.
    public static func route(
        purpose: PromptPurpose,
        level: IntelligenceLevel,
        connected: Set<BackendID>,
        pinned: Set<BackendID> = [],
        backendLock: BackendID? = nil,
        degraded: Set<BackendID> = [],
        limits: Limits = Limits(),
        excluding: Exclusion? = nil,
        codexPro: Bool = false,
        fallback: (model: String, effort: String)
    ) -> Resolution {
        let tiers = candidateTiers(purpose: purpose, level: level)
        let ranked = tiers.flatMap { $0 }
        func lane(_ backend: BackendID) -> BackendID {
            backend == .codexExec ? .codex : backend
        }
        func candidateLane(_ candidate: Candidate) -> BackendID? {
            BackendID.forModel(candidate.sku).map(lane)
        }

        var reachable = Set(connected.map(lane))
        if let lock = backendLock { reachable.insert(lane(lock)) }
        let lockedLane = backendLock.map(lane)
        func structurallyEligible(_ candidate: Candidate) -> Bool {
            guard let backend = candidateLane(candidate), reachable.contains(backend) else { return false }
            return lockedLane == nil || backend == lockedLane
        }

        func isExcluded(_ sku: String) -> Bool { excluding?.models.contains(sku) ?? false }

        // Whether the pin holds is a whole-route decision (it depends on there being *no*
        // usable candidate on any allowed lane anywhere), so it is settled before walking the
        // tiers; the per-tier filter below just applies the verdict.
        let pinnedLanes = Set(pinned.map(lane))
        let isPinned = !pinnedLanes.isEmpty
        func onPinnedLane(_ candidate: Candidate) -> Bool {
            candidateLane(candidate).map(pinnedLanes.contains) ?? false
        }
        // Candidates that clear every hard filter — what "an allowed lane still has something to
        // run" has to mean. With no exclusion this is exactly the quota-eligible set, so a
        // caller that passes none sees the behaviour unchanged.
        let unconstrained = ranked.filter {
            structurallyEligible($0) && !limits.contains(model: $0.sku) && !isExcluded($0.sku)
        }
        let pinHasNothingLeft = !unconstrained.contains(where: onPinnedLane)
        func pinIs(_ blocked: (Candidate) -> Bool) -> Bool {
            ranked.contains { structurallyEligible($0) && onPinnedLane($0) && blocked($0) }
        }
        // A pin expresses preference, not a request to launch against providers known to be
        // rejecting work — nor a lever for forcing a reserved model back into play. Restore it
        // automatically once an allowed lane has something to run again.
        let pinBypassedForLimit =
            isPinned && pinIs { limits.contains(model: $0.sku) } && lockedLane == nil
            && pinHasNothingLeft
        let pinBypassedForExclusion =
            isPinned && !pinBypassedForLimit && pinIs { isExcluded($0.sku) }
            && lockedLane == nil && pinHasNothingLeft
        let honorsPin = isPinned && !pinBypassedForLimit && !pinBypassedForExclusion
        let degradedLanes = Set(degraded.map(lane))

        // Walk the tiers (requested cell, then the fallback chain) and stop at the first one
        // with a usable candidate. Everything after this point works inside that single cell,
        // so a cost/quota swap can never quietly resolve out of a different level.
        func walk(honoringExclusion: Bool) -> (cell: [Candidate], demoted: Bool) {
            for tier in tiers {
                var usable = tier.filter {
                    structurallyEligible($0) && !limits.contains(model: $0.sku)
                        && !(honoringExclusion && isExcluded($0.sku))
                }
                if honorsPin { usable = usable.filter(onPinnedLane) }
                // Fallback lanes only run when nothing else in the cell can. Applied before the
                // incident demotion so an incident on a primary lane never promotes one either.
                let primary = usable.filter { !isFallbackLane(candidateLane($0)) }
                if !primary.isEmpty { usable = primary }
                guard !usable.isEmpty else { continue }
                // Demote (never drop) degraded lanes. A healthy alternative in the same cell
                // wins, but if every lane in it has an incident the purpose ranking stands —
                // an incident is a reason to prefer a sibling, not to leave the level.
                let healthy = usable.filter { candidate in
                    candidateLane(candidate).map { !degradedLanes.contains($0) } ?? false
                }
                if !healthy.isEmpty, healthy.count < usable.count { return (healthy, true) }
                return (usable, false)
            }
            return ([], false)
        }

        var (cell, demoted) = walk(honoringExclusion: true)
        // The exclusion is a preference the account may not be able to afford: rather than drop
        // the route onto the app default, drop the exclusion and say so. One retry only — quota
        // and structural eligibility still stand, so this can still come up empty.
        var exclusionBypassed = false
        if cell.isEmpty, excluding != nil {
            (cell, demoted) = walk(honoringExclusion: false)
            exclusionBypassed = !cell.isEmpty
        }

        guard let preferred = cell.first else {
            let clamped = EffortLadder.clampedEffort(
                fallback.effort, for: fallback.model, codexPro: codexPro)
            let quotaBlockedRoute = limits.contains(model: fallback.model) || ranked.contains {
                structurallyEligible($0) && limits.contains(model: $0.sku)
            }
            // A usage limit is always temporary, so say how temporary: the soonest window to
            // roll over among the blocked candidates is when routing starts working again.
            var blocked = "every compatible model is at its usage limit"
            let soonestReset = ranked
                .filter { structurallyEligible($0) && limits.contains(model: $0.sku) }
                .compactMap { limits.nextReset(forModel: $0.sku) }
                .min()
            if let asOf = limits.asOf, let soonestReset {
                let wait = soonestReset.timeIntervalSince(asOf)
                if wait > 0 { blocked += " (the first frees up in \(QuotaDuration.short(wait)))" }
            }
            let reason = quotaBlockedRoute
                ? "\(purpose.displayName) · \(level.displayName) — \(blocked)"
                : "\(purpose.displayName) · \(level.displayName) — no routed candidate on a connected provider, using your default"
            return Resolution(
                model: fallback.model, effort: clamped, purpose: purpose, level: level,
                reason: reason, isAvailable: !quotaBlockedRoute)
        }

        // Only candidates the competence band calls interchangeable are up for the swap; the
        // cost/benefit score then decides among them, preserving matrix order on exact ties.
        let swappable = interchangeable(within: cell)
        let pick =
            swappable.enumerated().max { lhs, rhs in
                let lhsScore = balanceScore(for: lhs.element, preferred: preferred, limits: limits)
                let rhsScore = balanceScore(for: rhs.element, preferred: preferred, limits: limits)
                if abs(lhsScore - rhsScore) > 0.000_001 { return lhsScore < rhsScore }
                return lhs.offset > rhs.offset
            }?.element ?? preferred

        var effort = pick.effort
        if pick.ultraEligible, codexPro, level == .max {
            effort = EffortLadder.proEffort
        }
        effort = EffortLadder.clampedEffort(effort, for: pick.sku, codexPro: codexPro)

        let selectedIndex = ranked.firstIndex(of: pick) ?? 0
        let preferredWasLimited = ranked[..<selectedIndex].contains {
            structurallyEligible($0) && limits.contains(model: $0.sku)
        }
        let skippedForExclusion = ranked[..<selectedIndex].first {
            structurallyEligible($0) && !limits.contains(model: $0.sku) && isExcluded($0.sku)
        }
        var reason = "\(purpose.displayName) · \(level.displayName) — \(rationale(for: pick.sku, effort: effort))"
        if let excluding, exclusionBypassed {
            reason += " (\(pick.sku) is \(excluding.reason), but it is the only model this account can run)"
        } else if pinBypassedForExclusion, let excluding {
            reason += " (the pinned provider only offers models \(excluding.reason); using the nearest available provider)"
        } else if let excluding, let skipped = skippedForExclusion {
            reason += " (\(skipped.sku) is \(excluding.reason); using the nearest available match)"
        }
        if pinBypassedForLimit {
            reason += " (pinned provider is at its usage limit; using the nearest available provider)"
        } else if preferredWasLimited {
            reason += " (preferred route is at its usage limit; using the nearest available match)"
        }
        if pick != preferred {
            let gap = abs(pick.competence - preferred.competence)
            let pickPace = limits.pacingScore(forModel: pick.sku)
            let preferredPace = limits.pacingScore(forModel: preferred.sku)
            let why: String
            if pickPace > preferredPace {
                why = limits.isUnderPressure(forModel: pick.sku)
                    ? "favored the provider with the more sustainable quota pace"
                    : "the preferred provider is using quota faster than its period is passing"
            } else if costTier(of: pick.sku) < costTier(of: preferred.sku) {
                why = "the same result one cost tier cheaper"
            } else {
                why = "the stronger of the two on this task"
            }
            reason += " (within \(gap) competence pts of \(preferred.sku) — \(why))"
        }
        if isFallbackLane(candidateLane(pick)), !preferredWasLimited, !pinBypassedForLimit,
            !(honorsPin && pinnedLanes.allSatisfy { isFallbackLane($0) }), !isFallbackLane(lockedLane)
        {
            reason += " (fallback lane — no Anthropic, OpenAI or Google model is available for this route)"
        }
        if demoted { reason += " (preferred lane has a provider incident)" }
        return Resolution(
            model: pick.sku, effort: effort, purpose: purpose, level: level, reason: reason,
            competence: pick.competence)
    }

    /// Route a prompt the deep classifier identifies as genuinely mixed-intent. The
    /// primary purpose chooses the route, raised when necessary to the secondary's cost
    /// tier at the same user-selected level.
    public static func routeMixed(
        primary: PromptPurpose,
        secondary: PromptPurpose,
        level: IntelligenceLevel,
        connected: Set<BackendID>,
        pinned: Set<BackendID> = [],
        backendLock: BackendID? = nil,
        degraded: Set<BackendID> = [],
        limits: Limits = Limits(),
        excluding: Exclusion? = nil,
        codexPro: Bool = false,
        fallback: (model: String, effort: String)
    ) -> Resolution {
        let primaryRoute = route(
            purpose: primary, level: level, connected: connected, pinned: pinned,
            backendLock: backendLock, degraded: degraded, limits: limits,
            excluding: excluding, codexPro: codexPro, fallback: fallback)
        guard primary != secondary else { return primaryRoute }
        let secondaryRoute = route(
            purpose: secondary, level: level, connected: connected, pinned: pinned,
            backendLock: backendLock, degraded: degraded, limits: limits,
            excluding: excluding, codexPro: codexPro, fallback: fallback)
        guard primaryRoute.isAvailable, secondaryRoute.isAvailable else { return primaryRoute }

        let secondaryFloor = costTier(of: secondaryRoute.model)
        guard costTier(of: primaryRoute.model) < secondaryFloor else {
            var result = primaryRoute
            result.reason += " (mixed with \(secondary.displayName); primary route already meets its tier)"
            return result
        }

        for candidateLevel in IntelligenceLevel.allCases where candidateLevel >= level {
            var candidate = route(
                purpose: primary, level: candidateLevel, connected: connected, pinned: pinned,
                backendLock: backendLock, degraded: degraded, limits: limits,
                excluding: excluding, codexPro: codexPro, fallback: fallback)
            guard candidate.isAvailable, costTier(of: candidate.model) >= secondaryFloor else {
                continue
            }
            // The slider remains the user's budget dial. Difficulty never changes it.
            candidate.level = level
            candidate.reason =
                "\(primary.displayName) + \(secondary.displayName) · \(level.displayName) — "
                + "primary route raised to the secondary intent's cost tier; "
                + rationale(for: candidate.model, effort: candidate.effort)
            return candidate
        }

        // Fail safe if a future matrix leaves the primary row without the required tier.
        var result = secondaryRoute
        result.purpose = primary
        result.reason =
            "\(primary.displayName) + \(secondary.displayName) · \(level.displayName) — "
            + "secondary route supplies the mixed-intent cost floor"
        return result
    }
}
