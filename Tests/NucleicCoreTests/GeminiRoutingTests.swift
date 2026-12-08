import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// The Google lane (Gemini 4 through Antigravity) and the two purposes added with it in December
/// 2026. These pin the placement decisions of docs/research/GEMINI4_ROUTING_2026-12.md, so a later
/// edit can't quietly tilt the matrix toward or away from any provider.
@Suite struct GeminiRoutingTests {
    private let fallback = (model: "claude-opus-5-5", effort: "high")
    private let allLanes: Set<BackendID> = [.claudeCode, .codex, .antigravity, .grok]
    private let geminiSKUs: Set<String> = ["gemini-4-neon", "gemini-4-carbon", "gemini-4-hydrogen"]

    // MARK: Catalog facts

    @Test func geminiSKUsRunOnAntigravityWithAntigravitysThinkingLevels() {
        for sku in geminiSKUs { #expect(BackendID.forModel(sku) == .antigravity, "\(sku)") }
        #expect(EffortLadder.efforts(for: "gemini-4-neon") == ["low", "medium", "high", "xhigh"])
        #expect(EffortLadder.efforts(for: "gemini-4-hydrogen") == ["low", "medium", "high", "xhigh"])
        #expect(EffortLadder.efforts(for: "gemini-4-carbon") == ["low", "medium", "high"])
        // agy's own default model keeps the single Auto mode.
        #expect(EffortLadder.efforts(for: "antigravity") == ["auto"])
    }

    @Test func geminiCostTiersFollowListPrice() {
        #expect(IntelligenceRouter.costTier(of: "gemini-4-hydrogen") == 1)  // $1.50 / $7.50, with Sonnet
        #expect(IntelligenceRouter.costTier(of: "gemini-4-neon") == 2)      // $3 / $15, with Opus
        #expect(IntelligenceRouter.costTier(of: "gemini-4-carbon") == 2)    // $4 / $20, Opus's price
    }

    // MARK: Matrix placement

    /// Neon and Hydrogen are the routed Gemini models; Carbon is offered in the picker but routed
    /// nowhere (Neon matches or beats it on most independent evals at a lower cost per task), and
    /// no Gemini model has a `max` rung.
    @Test func onlyNeonAndHydrogenAreRoutedAndNeverAtMax() {
        for (purpose, row) in IntelligenceRouter.matrix {
            for (level, cell) in row {
                let gemini = cell.filter { BackendID.forModel($0.sku) == .antigravity }
                #expect(gemini.count == 1, "\(purpose)/\(level) has \(gemini.count) Gemini candidates")
                for candidate in gemini {
                    #expect(candidate.sku != "gemini-4-carbon", "\(purpose)/\(level) routes Carbon")
                    #expect(candidate.effort != "max", "\(purpose)/\(level): no Gemini model has max")
                    if candidate.sku == "gemini-4-hydrogen" {
                        #expect(level <= .light || purpose == .quickFix, "\(purpose)/\(level): Hydrogen past Light")
                    }
                }
            }
        }
    }

    /// No credit for the unverified architecture claim: on `planning` Gemini never outscores the
    /// cell's leader by more than it does on comparable reasoning rows, and never leads past Quick.
    @Test func planningGivesGeminiNoArchitectureCredit() {
        for level in IntelligenceLevel.allCases where level > .quick {
            let cell = IntelligenceRouter.matrix[.planning]?[level] ?? []
            #expect(
                BackendID.forModel(cell.first?.sku ?? "") != .antigravity,
                "planning/\(level) ranks Gemini first without evidence")
        }
    }

    /// The independent data puts Neon first on data and document analysis, and Astra first on math
    /// and science; a fresh account signed in everywhere gets exactly that from Balanced up.
    @Test func newRowsFollowTheIndependentLeaders() {
        for level in [IntelligenceLevel.balanced, .deep, .max] {
            let analysis = IntelligenceRouter.route(
                purpose: .analysis, level: level, connected: allLanes, fallback: fallback)
            #expect(analysis.model == "gemini-4-neon", "analysis/\(level) → \(analysis.model)")
            let science = IntelligenceRouter.route(
                purpose: .mathScience, level: level, connected: allLanes, fallback: fallback)
            #expect(science.model == "gpt-6-astra", "mathScience/\(level) → \(science.model)")
        }
    }

    /// Claude keeps the two rows where independent data has it ahead of Gemini by more than the
    /// band: frontend (WebDev Arena) and writing at its top (AA-Briefcase).
    @Test func claudeKeepsFrontendAndWritingOnAFullAccount() {
        for level in IntelligenceLevel.allCases {
            let frontend = IntelligenceRouter.route(
                purpose: .frontendImpl, level: level, connected: allLanes, fallback: fallback)
            #expect(BackendID.forModel(frontend.model) == .claudeCode, "frontend/\(level) → \(frontend.model)")
        }
        for level in [IntelligenceLevel.deep, .max] {
            let writing = IntelligenceRouter.route(
                purpose: .writing, level: level, connected: allLanes, fallback: fallback)
            #expect(BackendID.forModel(writing.model) == .claudeCode, "writing/\(level) → \(writing.model)")
        }
    }

    /// The Google lane is a primary lane: it absorbs in-band work when another lane's quota runs
    /// ahead of its period, exactly as Claude and Codex do for each other.
    @Test func aPressuredClaudeLaneShedsInBandWorkToGemini() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let halfway = IntelligenceRouter.Limits.ResetHorizon(
            resetsAt: now.addingTimeInterval(5_000), windowLength: 10_000)
        let pressured = IntelligenceRouter.Limits(
            providerUtilization: [.claudeCode: 95, .codex: 0, .antigravity: 0],
            providerResets: [.claudeCode: halfway, .codex: halfway, .antigravity: halfway],
            asOf: now)
        // Backend · Deep: Opus 95, Neon 94, Astra 93 — Neon is the strongest unpressured peer.
        let unpressured = IntelligenceRouter.route(
            purpose: .backendImpl, level: .deep, connected: allLanes, fallback: fallback)
        #expect(unpressured.model == "claude-opus-5-5")
        let shed = IntelligenceRouter.route(
            purpose: .backendImpl, level: .deep, connected: allLanes, limits: pressured, fallback: fallback)
        #expect(shed.model == "gemini-4-neon", "routed \(shed.model)")
        #expect(shed.reason.contains("quota"))
    }

    /// …and the reverse: a pressured Google lane sheds to the others.
    @Test func aPressuredGoogleLaneShedsToTheOthers() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let halfway = IntelligenceRouter.Limits.ResetHorizon(
            resetsAt: now.addingTimeInterval(5_000), windowLength: 10_000)
        let pressured = IntelligenceRouter.Limits(
            providerUtilization: [.antigravity: 95, .codex: 0],
            providerResets: [.antigravity: halfway, .codex: halfway], asOf: now)
        let shed = IntelligenceRouter.route(
            purpose: .analysis, level: .deep, connected: allLanes, limits: pressured, fallback: fallback)
        #expect(shed.model == "gpt-6-astra", "routed \(shed.model)")
    }

    @Test func aGeminiOnlyAccountGetsGeminiEverywhere() {
        for purpose in PromptPurpose.allCases {
            for level in IntelligenceLevel.allCases {
                let r = IntelligenceRouter.route(
                    purpose: purpose, level: level, connected: [.antigravity], fallback: fallback)
                #expect(geminiSKUs.contains(r.model), "\(purpose)/\(level) → \(r.model)")
                #expect(EffortLadder.efforts(for: r.model).contains(r.effort))
            }
        }
    }

    @Test func aGooglePinHoldsAndYieldsOnlyToItsQuota() {
        let pinned = IntelligenceRouter.route(
            purpose: .debugging, level: .deep, connected: allLanes, pinned: [.antigravity], fallback: fallback)
        #expect(pinned.model == "gemini-4-neon")
        let exhausted = IntelligenceRouter.route(
            purpose: .debugging, level: .deep, connected: allLanes, pinned: [.antigravity],
            limits: .init(providers: [.antigravity]), fallback: fallback)
        #expect(BackendID.forModel(exhausted.model) != .antigravity)
        #expect(exhausted.reason.contains("pinned provider is at its usage limit"))
    }

    // MARK: Antigravity quota

    /// What agy 1.5.25's quota types serialize to (`groups` of `buckets` with `window_id`,
    /// `remaining_fraction`, `reset_time`); the Claude group is ignored.
    private static let usageJSON = Data(
        """
        {"plan_info": {"tier_display_name": "Google AI Pro"},
         "groups": [
           {"group_name": "Gemini models", "buckets": [
             {"window_id": "weekly", "remaining_fraction": 0.4, "reset_time": "2026-12-10T00:00:00Z"},
             {"window_id": "five_hour", "remaining_fraction": 0.9, "reset_time": "2026-12-07T05:00:00Z"}]},
           {"group_name": "Claude models", "buckets": [
             {"window_id": "weekly", "remaining_fraction": 0.0, "reset_time": "2026-12-10T00:00:00Z"}]}],
         "model_availability": [
           {"model_id": "gemini-4-carbon-high", "available": false},
           {"model_id": "gemini-4-neon-high", "available": true}]}
        """.utf8)

    @Test func usageParsesTheGeminiGroupOnly() throws {
        let usage = try #require(AntigravityUsage.parse(Self.usageJSON))
        #expect(usage.windows.count == 2)
        let weekly = try #require(usage.windows.first { $0.kind == .weekly })
        #expect(abs(weekly.utilization - 60) < 0.001)
        #expect(weekly.resetsAt == ISO8601DateFormatter().date(from: "2026-12-10T00:00:00Z"))
        #expect(usage.windows.contains { $0.kind == .fiveHour && abs($0.utilization - 10) < 0.001 })
        #expect(usage.unavailableModels == ["gemini-4-carbon"])
    }

    @Test func usageParsingToleratesCamelCaseAndProtoTimestamps() throws {
        let camel = Data(
            """
            {"quotaSummary": {"groups": [{"groupName": "Gemini", "buckets": [
              {"windowId": "WEEKLY", "remainingFraction": 0.25, "resetTime": {"seconds": 1796860800}}]}]}}
            """.utf8)
        let usage = try #require(AntigravityUsage.parse(camel))
        #expect(usage.windows == [
            .init(kind: .weekly, remainingFraction: 0.25, resetsAt: Date(timeIntervalSince1970: 1_796_860_800)),
        ])
        #expect(AntigravityUsage.parse(Data("{\"unrelated\": true}".utf8)) == nil)
        #expect(AntigravityUsage.parse(Data("not json".utf8)) == nil)
    }

    @Test func antigravityUsageFeedsTheRouterLikeClaudesWindows() throws {
        let usage = try #require(AntigravityUsage.parse(Self.usageJSON))
        // 2026-12-07T03:00Z: the five-hour window (resetting 05:00) is 60% elapsed with 10% used, on
        // pace; the weekly one (resetting 12-10 00:00) is ~59% elapsed with 60% used, just ahead of
        // pace, so it binds.
        let now = try #require(ISO8601DateFormatter().date(from: "2026-12-07T03:00:00Z"))
        let limits = IntelligenceRouter.Limits(
            claudeUsage: nil, codexUsage: nil, antigravityUsage: usage, claudeRateLimit: nil, now: now)
        #expect(abs((limits.providerUtilization[.antigravity] ?? 0) - 60) < 0.001)
        let weeklyLength: TimeInterval = 7 * 86_400
        #expect(abs((limits.providerResets[.antigravity]?.windowLength ?? 0) - weeklyLength) < 1)
        #expect(limits.isUnderPressure(forModel: "gemini-4-neon"))
        #expect(!limits.contains(model: "gemini-4-neon"))
        let exhausted = AntigravityUsage(windows: [.init(kind: .fiveHour, remainingFraction: 0, resetsAt: now)])
        let blocked = IntelligenceRouter.Limits(
            claudeUsage: nil, codexUsage: nil, antigravityUsage: exhausted, claudeRateLimit: nil, now: now)
        #expect(blocked.contains(model: "gemini-4-hydrogen"))
    }

    @Test func modelsThePlanLacksAreExcludedNotTheLane() {
        let usage = AntigravityUsage(windows: [], unavailableModels: ["gemini-4-neon"])
        let limits = IntelligenceRouter.Limits(
            claudeUsage: nil, codexUsage: nil, antigravityUsage: usage, claudeRateLimit: nil, now: Date())
        #expect(limits.contains(model: "gemini-4-neon"))
        #expect(!limits.contains(model: "gemini-4-hydrogen"))
        // A Gemini-only account on a plan without Neon still gets a Gemini route.
        let r = IntelligenceRouter.route(
            purpose: .debugging, level: .deep, connected: [.antigravity], limits: limits, fallback: fallback)
        #expect(r.model == "gemini-4-hydrogen")
    }

    // MARK: Classification

    @Test func dataAndMathPromptsClassifyIntoTheNewRows() {
        let analysis = HeuristicPurposeClassifier.classify(
            "Load the churn dataset and give me summary statistics by cohort")
        #expect(analysis.purpose == .analysis)
        #expect(analysis.confidence == .high)
        let math = HeuristicPurposeClassifier.classify(
            "Prove that the integral converges and derive a closed form for it")
        #expect(math.purpose == .mathScience)
        #expect(math.confidence == .high)
    }

    @Test func codeWorkDoesNotDriftIntoTheNewRows() {
        // "analyze" alone is review-shaped (people analyze functions), a file format is not data
        // analysis, and "regression" is a bug.
        #expect(HeuristicPurposeClassifier.classify("analyze this function and explain what it does").purpose != .analysis)
        #expect(HeuristicPurposeClassifier.classify("plan and implement the CSV export").purpose != .analysis)
        #expect(HeuristicPurposeClassifier.classify("there's a regression in the login flow, it crashes").purpose == .debugging)
        // Adversarial framings are still read first.
        #expect(HeuristicPurposeClassifier.classify("prove me wrong: tear this design apart").purpose == .adversarialReview)
    }

    @Test func modelLayersCanNameTheNewLabelsButTheCoreMLLabelsAreUnchanged() {
        #expect(PromptPurpose.fromClassifierToken("ANALYSIS") == .analysis)
        #expect(PromptPurpose.fromClassifierToken("mathscience") == .mathScience)
        #expect(PurposeVerdict.fromModelLine("ANALYSIS|HIGH|spreadsheet work", source: .afm)?.purpose == .analysis)
        // The bundled Core ML model's trained labels: it refuses to load if these change.
        #expect(PromptPurpose.classifiable.map(\.rawValue) == [
            "planning", "backendImpl", "frontendImpl", "quickFix", "refactor", "debugging", "review", "writing",
        ])
        #expect(PromptPurpose.actionable.contains(.analysis) && PromptPurpose.actionable.contains(.mathScience))
    }
}
