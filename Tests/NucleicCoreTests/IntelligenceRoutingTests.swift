import Foundation
import NucleicProtocol
import Testing

@testable import NucleicCore

/// Locks the Intelligence router's research-derived invariants: every purpose × level cell
/// resolves to a real, supported (model, effort) for every connected-provider combination;
/// cost never decreases as the slider rises; and the per-model rules the July-2026 research
/// established (Opus 5 never above `high`, Fable only at Deep/Max, Haiku only on the light
/// review/writing rows, `max` effort reserved for Fable's planning/debugging cells, `ultra`
/// only for a Pro account at Max on Sol) hold for the whole matrix — so a future matrix edit
/// can't silently reintroduce the misrouting failure modes the slider exists to prevent.
@Suite struct IntelligenceRoutingTests {
    private let allLevels = IntelligenceLevel.allCases
    private let allPurposes = PromptPurpose.allCases
    private let fallback = (model: "claude-opus-5", effort: "high")
    private let connectedCombos: [Set<BackendID>] = [
        [], [.claudeCode], [.codex], [.claudeCode, .codex],
    ]

    // MARK: Matrix shape

    @Test func everyCellCoversBothLanes() {
        for purpose in allPurposes {
            for level in allLevels {
                let cell = IntelligenceRouter.matrix[purpose]?[level]
                #expect(cell != nil, "missing cell \(purpose)/\(level)")
                let backends = Set((cell ?? []).compactMap { BackendID.forModel($0.sku) })
                #expect(
                    backends.isSuperset(of: [.claudeCode, .codex]),
                    "\(purpose)/\(level) must offer a Claude and a GPT lane")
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
            for lane in [Set<BackendID>([.claudeCode]), Set<BackendID>([.codex])] {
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

    @Test func opusNeverExceedsHighEffort() {
        for (purpose, row) in IntelligenceRouter.matrix {
            for (level, cell) in row {
                for candidate in cell where candidate.sku.hasPrefix("claude-opus") {
                    #expect(
                        ["low", "medium", "high"].contains(candidate.effort),
                        "\(purpose)/\(level): Opus past its measured peak (\(candidate.effort))")
                }
            }
        }
    }

    @Test func fableOnlyAtDeepAndMax() {
        for (purpose, row) in IntelligenceRouter.matrix {
            for (level, cell) in row {
                for candidate in cell where candidate.sku.hasPrefix("claude-fable") {
                    #expect(
                        level >= .deep,
                        "\(purpose)/\(level): Fable on a low tier overpays for routine work")
                }
            }
        }
    }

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

    @Test func maxEffortReservedForFablePlanningAndDebugging() {
        for (purpose, row) in IntelligenceRouter.matrix {
            for (level, cell) in row {
                for candidate in cell where candidate.effort == "max" {
                    #expect(candidate.sku.hasPrefix("claude-fable"))
                    #expect([PromptPurpose.planning, .debugging].contains(purpose))
                    #expect(level == .max, "\(purpose)/\(level)")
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

    // MARK: Misroute damage bound

    /// The binding accuracy invariant: even when the heuristic classifier mislabels a
    /// fixture, routing its *predicted* purpose lands within one cost tier of routing the
    /// *true* purpose, at every level and in every lane — so a misclassification can never
    /// cause the 12× overpay (or a hard task on a toy model) the feature exists to prevent.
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
                    #expect(
                        drift <= 1,
                        """
                        "\(fixture.prompt)": predicted \(predicted) vs true \(truth) drifts \
                        \(drift) tiers at \(level) with \(connected)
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
