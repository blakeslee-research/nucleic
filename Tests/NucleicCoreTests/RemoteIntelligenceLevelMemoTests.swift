import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore
@testable import NucleicProjection

/// The `sessionSummaries()` pass shares one routing posture across its rows and memoizes the rail
/// inference on it, `wireSummary` infers the stop once for both the summary and the session facet,
/// and the facet codec builds its `JSONValue` in place. None of that may change a published byte.
///
/// How "before" is reproduced: the pre-change inference survives verbatim as
/// `AppStore.referenceClosestIntelligenceLevel` (five `routeRemote` calls against live state), the
/// pre-change `railIntelligenceLevel` body is copied below as `referenceRailLevel` on top of it,
/// and the pre-change facet encoding survives as `NucleicFacetCodec.roundTripEncode`. Those were
/// the only inputs to `wireSummary` the change touched; every other field still comes from the
/// same code. So a pass summary whose `routedLevel` and facet bytes match those references is the
/// summary the pre-change code published.
@MainActor
@Suite("Remote Intelligence level memo", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct RemoteIntelligenceLevelMemoTests {
    private func makeStore(repo: GitTestRepo) -> AppStore {
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let store = AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            backendFactory: { _ in ScriptedBackend { _, _ in } })
        store.defaultModel = "sonnet"
        store.defaultEffort = "medium"
        store.defaultSupervisorModel = "fable-5"
        store.defaultSupervisorEffort = "max"
        return store
    }

    /// The pre-change `railIntelligenceLevel`, unmemoized.
    private func referenceRailLevel(_ store: AppStore, _ session: Session) -> Int? {
        if let recorded = session.routedLevel { return recorded }
        guard store.intelligenceRoutingEnabled,
              IntelligenceRouter.supportsInSessionRouting(on: session.backend),
              !OrchestrationMode.isOrchestra(session.effort),
              let model = session.model ?? store.defaultModel
        else { return nil }
        let effort = EffortLadder.clampedEffort(
            session.effort ?? store.defaultEffort ?? EffortLadder.fallbackEffort,
            for: model, codexPro: store.isCodexPro)
        return store.referenceClosestIntelligenceLevel(
            toModel: model,
            effort: effort,
            purpose: session.routedPurpose.flatMap(PromptPurpose.init(rawValue:)) ?? .general,
            backendLock: session.backend,
            anchoredAt: store.defaultIntelligenceLevel
        ).rawValue
    }

    // MARK: - Sweep inputs

    private static let models: [String] =
        IntelligenceRouter.routedModels.sorted() + ["opus", "sonnet", "mystery-model"]
    private static let efforts = ["low", "medium", "high", "xhigh", "max", EffortLadder.proEffort]
    private static let backends: [BackendID] = [.claudeCode, .codex, .codexExec, .grok, .opencode]

    // MARK: - closestIntelligenceLevel

    /// Every (purpose × anchor) of the matrix against every routed model, a few aliases, the
    /// effort ladder and each backend lane, routed in-lane and off-lane. One shared posture, so
    /// the second lookup of each key is a memo hit and must still agree with the reference.
    @Test func memoizedInferenceMatchesTheReferenceAcrossTheMatrix() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let posture = AppStore.RailRoutingPosture(store)
        var keys = 0
        for purpose in PromptPurpose.allCases {
            for anchor in IntelligenceLevel.allCases {
                for backend in Self.backends {
                    for model in Self.models {
                        for effort in Self.efforts {
                            let reference = store.referenceClosestIntelligenceLevel(
                                toModel: model, effort: effort, purpose: purpose,
                                backendLock: backend, anchoredAt: anchor)
                            for _ in 0..<2 {
                                let memoized = store.closestIntelligenceLevel(
                                    toModel: model, effort: effort, purpose: purpose,
                                    backendLock: backend, anchoredAt: anchor, posture: posture)
                                #expect(
                                    memoized == reference,
                                    "\(purpose) \(anchor) \(backend) \(model) \(effort)")
                            }
                            #expect(
                                store.closestIntelligenceLevel(
                                    toModel: model, effort: effort, purpose: purpose,
                                    backendLock: backend, anchoredAt: anchor) == reference)
                            keys += 1
                        }
                    }
                }
            }
        }
        // Every key was computed once and then served from the memo.
        #expect(posture.closest.count == keys)
    }

    /// Quota postures the test store can't reach through live state: exhausted lanes, exhausted
    /// model families, pacing pressure, and Codex Pro's effort ladder. A memo hit must return what
    /// a fresh posture over the same inputs computes.
    @Test func memoHitsMatchFreshPosturesUnderQuotaPressure() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let asOf = Date(timeIntervalSince1970: 1_700_000_000)
        let opusSKUs = Set(IntelligenceRouter.routedModels.filter { $0.hasPrefix("claude-opus") })
        let limitSets: [IntelligenceRouter.Limits] = [
            IntelligenceRouter.Limits(),
            IntelligenceRouter.Limits(providers: [.claudeCode]),
            IntelligenceRouter.Limits(providers: [.codex, .grok]),
            IntelligenceRouter.Limits(models: opusSKUs),
            IntelligenceRouter.Limits(modelUtilization: ["claude-sonnet-5-5": 100]),
            IntelligenceRouter.Limits(
                providerUtilization: [.claudeCode: 90, .codex: 10],
                providerResets: [
                    .claudeCode: .init(resetsAt: asOf.addingTimeInterval(4 * 3600), windowLength: 5 * 3600),
                    .codex: .init(resetsAt: asOf.addingTimeInterval(86_400), windowLength: 7 * 86_400),
                ],
                asOf: asOf),
        ]
        for limits in limitSets {
            for codexPro in [false, true] {
                let shared = AppStore.RailRoutingPosture(
                    connected: [.claudeCode, .codex], degraded: [.codex], limits: limits,
                    codexPro: codexPro)
                for purpose in PromptPurpose.allCases {
                    for anchor in [IntelligenceLevel.quick, .max] {
                        for backend in [BackendID.claudeCode, .codex, .grok] {
                            for model in IntelligenceRouter.routedModels.sorted() {
                                for effort in ["low", "high", "max", EffortLadder.proEffort] {
                                    let fresh = store.closestIntelligenceLevel(
                                        toModel: model, effort: effort, purpose: purpose,
                                        backendLock: backend, anchoredAt: anchor,
                                        posture: AppStore.RailRoutingPosture(
                                            connected: [.claudeCode, .codex], degraded: [.codex],
                                            limits: limits, codexPro: codexPro))
                                    for _ in 0..<2 {
                                        let memoized = store.closestIntelligenceLevel(
                                            toModel: model, effort: effort, purpose: purpose,
                                            backendLock: backend, anchoredAt: anchor,
                                            posture: shared)
                                        #expect(memoized == fresh)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - sessionSummaries

    /// A fixture of chats covering recorded stops, inferred stops (alias and full SKUs, every
    /// effort, an unset model), an Orchestra chat and an archived one, published under several
    /// anchors and with routing off.
    @Test func passSummariesMatchThePreChangeOutput() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let fixtures: [(model: String?, effort: String?, routing: RoutingNote?)] = [
            ("opus", "high", nil),
            ("sonnet", "medium", nil),
            ("claude-haiku-5-5", "low", nil),
            ("claude-opus-5-5", "max", nil),
            ("claude-fable-5-2", "xhigh", nil),
            ("claude-sonnet-5-5", nil, nil),
            (nil, nil, nil),
            ("opus", "high", RoutingNote(purpose: .debugging, level: .deep, reason: "test")),
            ("sonnet", "low", RoutingNote(purpose: .writing, level: .quick, reason: "test")),
        ]
        var ids: [SessionID] = []
        for (index, fixture) in fixtures.enumerated() {
            ids.append(try await store.createSession(
                in: project, title: "chat \(index)", prompt: "", model: fixture.model,
                effort: fixture.effort, routing: fixture.routing))
        }
        let orchestra = try await store.createSession(
            in: project, title: "orchestra", prompt: "", model: "opus", effort: "high")
        try await store.setSessionEffort(orchestra, OrchestrationMode.effortSentinel)
        ids.append(orchestra)

        let settings: [(anchor: IntelligenceLevel, routingEnabled: Bool)] = [
            (.balanced, true), (.quick, true), (.max, true), (.deep, false),
        ]
        for (anchor, routingEnabled) in settings {
            store.defaultIntelligenceLevel = anchor
            store.intelligenceRoutingEnabled = routingEnabled
            let pass = await store.sessionSummaries()
            #expect(Set(pass.map(\.sessionID)) == Set(ids))
            for summary in pass {
                let session = try #require(await store.liveSnapshot(summary.sessionID)).session
                let expected = referenceRailLevel(store, session)
                #expect(summary.routedLevel == expected)
                #expect(summary.nucleicFacet?.routedLevel == expected)
                let referenceFacet = NucleicFacetCodec.roundTripEncode(
                    store.nucleicSessionFacet(for: session, routedLevel: expected))?
                    .canonicalString()
                #expect(referenceFacet != nil)
                #expect(
                    summary.appFacets?[NucleicFacetNamespace.session]?.canonicalString()
                        == referenceFacet)
                // The single-summary path, which captures its own posture, agrees.
                #expect(store.railIntelligenceLevel(for: session) == expected)
                #expect(
                    NucleicFacetCodec.encode(store.nucleicSessionFacet(for: session))?
                        .canonicalString() == referenceFacet)
                let single = try #require(
                    await store.snapshot(summary.sessionID, sinceSeq: nil)).summary
                #expect(single.routedLevel == expected)
                #expect(
                    single.appFacets?[NucleicFacetNamespace.session]?.canonicalString()
                        == referenceFacet)
            }
        }
    }
}

/// `NucleicFacetCodec.encode` builds in place what `roundTripEncode` serializes and parses.
@Suite("Facet codec in-place build", .hostGitTestTrust)
struct NucleicFacetCodecDirectBuildTests {
    private struct Edge: Codable {
        enum Kind: String, Codable { case one, two }
        var string = "slash/and \"quote\" \u{1F600} \u{0}"
        var bool = true
        var int = -42
        var int64: Int64 = 1_700_000_000_123
        var uint8: UInt8 = 255
        var double = 0.1
        var whole = 3.0
        var list = [1, 2, 3]
        var nested = [["a"], [], ["b", "c"]]
        var map = ["x": 1, "y": 2]
        var intMap = [3: "three", 1: "one"]
        var kind = Kind.two
        var absent: String?
        var empty: [String: Int] = [:]
        var big: Int64?
        var negativeZero: Double?
        var float: Float?
        var date: Date?
        var data: Data?
        var url: URL?
        var nan: Double?
    }

    private struct Wrapper<Value: Codable>: Codable { var value: Value }

    private func expectIdentical<Value: Encodable>(
        _ value: Value, builtInPlace: Bool? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let direct = NucleicFacetCodec.encode(value)
        let reference = NucleicFacetCodec.roundTripEncode(value)
        #expect(direct == reference, sourceLocation: sourceLocation)
        #expect(
            direct?.canonicalString() == reference?.canonicalString(),
            sourceLocation: sourceLocation)
        if let builtInPlace {
            #expect(
                ((try? NucleicFacetCodec.DirectBuild.build(value)) != nil) == builtInPlace,
                sourceLocation: sourceLocation)
        }
    }

    @Test func edgeValuesMatchTheRoundTrip() {
        expectIdentical(Edge(), builtInPlace: true)
        var edge = Edge()
        edge.big = 9_007_199_254_740_993
        expectIdentical(edge, builtInPlace: false)
        edge = Edge(); edge.negativeZero = -0.0
        expectIdentical(edge, builtInPlace: false)
        edge = Edge(); edge.float = 0.1
        expectIdentical(edge, builtInPlace: false)
        edge = Edge(); edge.date = Date(timeIntervalSince1970: 1_700_000_000.25)
        expectIdentical(edge, builtInPlace: false)
        edge = Edge(); edge.data = Data([0, 1, 2, 255])
        expectIdentical(edge, builtInPlace: false)
        edge = Edge(); edge.url = URL(string: "https://example.com/a?b=c")
        expectIdentical(edge, builtInPlace: false)
        // Not encodable at all: both produce nil.
        edge = Edge(); edge.nan = .nan
        expectIdentical(edge, builtInPlace: false)
        #expect(NucleicFacetCodec.encode(edge) == nil)
    }

    @Test func numbersMatchTheRoundTrip() {
        let doubles: [Double] = [
            0, 1, -1, 0.1, 1.0 / 3, 1e-7, 1e21, 123_456.789, .pi, -2.5e-300,
            .leastNonzeroMagnitude, .greatestFiniteMagnitude, 9_007_199_254_740_992,
            9_007_199_254_740_994, 4_503_599_627_370_495.5,
        ]
        for value in doubles {
            expectIdentical(Wrapper(value: value))
            expectIdentical(Wrapper(value: -value))
        }
        let integers: [Int64] = [
            0, 1, -1, 1 << 53, -(1 << 53), (1 << 53) + 1, .max, .min, 1_700_000_000_123,
        ]
        for value in integers { expectIdentical(Wrapper(value: value)) }
        let unsignedIntegers: [UInt64] = [UInt64.max, 1 << 53, (1 << 53) + 1]
        for value in unsignedIntegers { expectIdentical(Wrapper(value: value)) }
    }

    /// The facet `wireSummary` publishes takes the in-place path, fully populated or bare.
    @Test func sessionFacetIsBuiltInPlace() {
        let full = NucleicSessionFacet(
            version: 1,
            orchestra: true,
            orchestraBatch: NucleicOrchestraBatchFacet(id: "b", name: "batch", purpose: "p"),
            orchestraSequence: NucleicOrchestraSequenceFacet(
                id: "s", name: "seq", purpose: nil, step: 2, count: 3,
                dependsOnWorkerID: SessionID.generate()),
            autoShip: false,
            routedLevel: 3,
            routedPurpose: "debugging",
            autoShipFailed: true,
            autoShipConflict: false,
            lastEventWasAutoship: true,
            workerActivity: NucleicWorkerActivityFacet(
                kind: "tool", verb: "Editing", detail: "a/b.swift", toolName: "Edit",
                sinceMs: 1_700_000_000_123),
            workerLocks: [
                NucleicWorkerLockFacet(state: "acquired", paths: ["a", "b/c"]),
                NucleicWorkerLockFacet(state: "released", paths: []),
            ],
            pullRequest: NucleicPullRequestFacet(
                number: 42, title: "Fix", state: "open", checks: "pass",
                url: "https://github.com/o/r/pull/42", repo: "o/r", host: "github.com"),
            waitingForAccess: true,
            lockWait: NucleicLockWaitFacet(
                files: ["x"], holders: ["other"], sinceMs: 1_700_000_000_000, deadlocked: false,
                unreachableHolders: [
                    .init(
                        sessionID: "id", title: "t", host: "Mac", sinceMs: 1, releasesAtMs: 2),
                ]),
            pullRequestBase: "main")
        expectIdentical(full, builtInPlace: true)
        expectIdentical(NucleicSessionFacet(), builtInPlace: true)
        #expect(
            NucleicFacetCodec.setting(full, namespace: NucleicFacetNamespace.session)
                == [NucleicFacetNamespace.session: NucleicFacetCodec.roundTripEncode(full)!])
    }
}
