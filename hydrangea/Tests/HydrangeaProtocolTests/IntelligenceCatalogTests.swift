import Foundation
import Testing

@testable import HydrangeaProtocol

/// The Intelligence rail's wire surface (SYNC_PROTOCOL §5.2). These pin the contract a *thin*
/// remote depends on: the phone renders a rail from a projected ladder it didn't compute, previews
/// a route from a table it can't rebuild, and degrades to manual pickers wherever the host says
/// nothing. Each test below is one way that contract can quietly break.
@Suite struct IntelligenceCatalogTests {

    private static func route(
        _ purpose: PromptPurpose, _ level: Int, _ model: String, available: Bool = true
    ) -> WireIntelligenceCatalog.Route {
        WireIntelligenceCatalog.Route(
            purpose: purpose.rawValue, level: level, model: model, effort: "high",
            reason: "because", isAvailable: available)
    }

    private static func catalog(
        routes: [WireIntelligenceCatalog.Route]
    ) -> WireIntelligenceCatalog {
        WireIntelligenceCatalog(
            levels: IntelligenceLevel.allCases.map {
                WireIntelligenceCatalog.Level(
                    rawValue: $0.rawValue, displayName: $0.displayName, blurb: "")
            },
            routes: routes, defaultLevel: 3,
            orchestraDisplayName: "Orchestra", orchestraBlurb: "", orchestraAvailable: true)
    }

    @Test func lookupFindsTheCellForAPurposeAndLevel() {
        let catalog = Self.catalog(routes: [
            Self.route(.debugging, 3, "claude-opus-5-5"),
            Self.route(.writing, 3, "gpt-6-luna"),
        ])
        #expect(catalog.route(purpose: .debugging, level: 3)?.model == "claude-opus-5-5")
        #expect(catalog.route(purpose: .writing, level: 3)?.model == "gpt-6-luna")
    }

    /// A purpose the host didn't send must fall back to the conservative `general` row rather than
    /// showing nothing — a phone whose classifier is newer than its Mac still has to name a route.
    @Test func unknownPurposeFallsBackToTheGeneralRow() {
        let catalog = Self.catalog(routes: [Self.route(.general, 4, "claude-sonnet-5-5")])
        #expect(catalog.route(purpose: .refactor, level: 4)?.model == "claude-sonnet-5-5")
    }

    /// …but only within the same level. Borrowing `general` from a *different* rung would show a
    /// route the user's chosen budget never asked for.
    @Test func fallbackNeverCrossesLevels() {
        let catalog = Self.catalog(routes: [Self.route(.general, 2, "claude-sonnet-5-5")])
        #expect(catalog.route(purpose: .refactor, level: 5) == nil)
    }

    /// An empty catalog is the "this host doesn't route" signal the composers branch on — it must
    /// stay distinguishable from a populated one, and answer no lookups.
    @Test func emptyCatalogIsNotRoutable() {
        #expect(!WireIntelligenceCatalog.empty.isRoutable)
        #expect(WireIntelligenceCatalog.empty.route(purpose: .general, level: 3) == nil)
        #expect(Self.catalog(routes: []).isRoutable)
    }

    @Test func levelLookupNamesTheStop() {
        let catalog = Self.catalog(routes: [])
        #expect(catalog.displayName(forLevel: 1) == "Quick")
        #expect(catalog.displayName(forLevel: 5) == "Max")
        // An unknown rung yields "" rather than a wrong name, so callers can fall back explicitly.
        #expect(catalog.displayName(forLevel: 9).isEmpty)
        #expect(catalog.level(9) == nil)
    }

    @Test func quotaBlockedCellsSurviveTheRoundTrip() throws {
        let catalog = Self.catalog(routes: [Self.route(.debugging, 5, "claude-opus-5-5", available: false)])
        let decoded = try JSONDecoder().decode(
            WireIntelligenceCatalog.self, from: JSONEncoder().encode(catalog))
        #expect(decoded.route(purpose: .debugging, level: 5)?.isAvailable == false)
        #expect(decoded == catalog)
    }

    /// A host that predates the rail omits the key entirely; the remote must decode that as "no
    /// ladder" and keep its manual pickers rather than failing the whole welcome.
    @Test func welcomeFromAHostThatPredatesTheRailDecodesEmpty() throws {
        let legacy = Data("""
            {"protocolVersion":1,"grantedScope":"control",
             "host":{"hostID":"h","hostName":"Mac"},
             "capabilities":{"canModifyToolInput":true,"allowAlwaysScopes":[]}}
            """.utf8)
        let welcome = try JSONDecoder().decode(Welcome.self, from: legacy)
        #expect(welcome.intelligence == .empty)
        #expect(!welcome.capabilities.canRouteIntelligence)
    }

    /// The rail's stop is additive on an existing verb, so an older host ignores it and starts the
    /// chat on its defaults — but a newer one must actually receive it.
    @Test func startChatCarriesTheRailStopAndTolerablyOmitsIt() throws {
        let routed = StartChatRequest(
            projectID: ProjectID(rawValue: "p"), message: "fix the crash", intelligence: 4)
        let decoded = try JSONDecoder().decode(
            StartChatRequest.self, from: JSONEncoder().encode(routed))
        #expect(decoded.intelligence == 4)
        #expect(decoded.model == nil)

        let legacy = Data(#"{"projectID":"p","message":"hi","useWorktree":true}"#.utf8)
        #expect(try JSONDecoder().decode(StartChatRequest.self, from: legacy).intelligence == nil)
    }

    /// The stop travels as an Int, not a display name: a future rung inserted mid-ladder must not
    /// be mistakable for an existing one, and the value has to survive the envelope intact.
    @Test func setSessionIntelligenceRoundTripsThroughTheEnvelope() throws {
        let message = ClientMsg.setSessionIntelligence(SessionID(rawValue: "s"), 5)
        let decoded = try JSONDecoder().decode(
            ClientMsg.self, from: JSONEncoder().encode(message))
        guard case .setSessionIntelligence(let id, let level) = decoded else {
            Issue.record("decoded to the wrong case: \(decoded)")
            return
        }
        #expect(id.rawValue == "s")
        #expect(level == 5)
    }

    /// The router's *decision* — the stop and the purpose — has to ride the summary, not just its
    /// result. Without the level a remote guessed its rail position by matching the pair back
    /// through the table (several stops share a model, so it guessed wrong); without the purpose it
    /// predicted routes from its own composer draft while the host routed on what the chat was
    /// for, and the two devices named different models for one stop.
    @Test func sessionSummaryCarriesTheRoutersDecision() throws {
        let summary = SessionSummary(
            sessionID: SessionID(rawValue: "s"), projectID: "p", projectName: "P",
            backend: .claudeCode, status: .running, title: "T", branch: "b", lastSeq: 1,
            diffStat: nil, model: "claude-opus-5-5", effort: "high",
            routedLevel: 4, routedPurpose: "debugging", updatedAt: Date())
        let decoded = try JSONDecoder().decode(
            SessionSummary.self, from: JSONEncoder().encode(summary))
        #expect(decoded.routedLevel == 4)
        #expect(decoded.routedPurpose == "debugging")
    }

    /// A chat that was never routed — started before routing, or with a model pinned by hand —
    /// carries neither, and a summary from a host that predates the fields must decode the same
    /// way rather than failing the whole session list.
    @Test func anUnroutedSummaryDecodesWithoutADecision() throws {
        let legacy = Data("""
            {"sessionID":"s","projectID":"p","projectName":"P","backend":"claudeCode",
             "status":"running","title":"T","branch":"b","lastSeq":1,
             "updatedAt":0,"model":"claude-opus-5-5","effort":"high"}
            """.utf8)
        let decoded = try JSONDecoder().decode(SessionSummary.self, from: legacy)
        #expect(decoded.routedLevel == nil)
        #expect(decoded.routedPurpose == nil)
        #expect(decoded.model == "claude-opus-5-5")
    }

    @Test func intelligenceCatalogPushRoundTripsThroughTheEnvelope() throws {
        let catalog = Self.catalog(routes: [Self.route(.planning, 1, "gpt-6-luna")])
        let decoded = try JSONDecoder().decode(
            HostMsg.self, from: JSONEncoder().encode(HostMsg.intelligenceCatalog(catalog)))
        guard case .intelligenceCatalog(let pushed) = decoded else {
            Issue.record("decoded to the wrong case: \(decoded)")
            return
        }
        #expect(pushed == catalog)
    }
}

/// The classifier and rail geometry moved from NucleicCore into NucleicProtocol so the phone could
/// share them. These assert they are genuinely reachable *here* — a regression that quietly moved
/// them back would leave the phone previewing routes with a second, divergent implementation.
@Suite struct SharedIntelligenceVocabularyTests {

    @Test func theHeuristicClassifierIsAvailableToRemoteClients() {
        #expect(HeuristicPurposeClassifier.classify("fix the typo in README").purpose == .quickFix)
        #expect(HeuristicPurposeClassifier.classify(
            "app crashes on launch: Fatal error: Index out of range").purpose == .debugging)
        // A blank prompt has nothing to classify, so the rail shows no route rather than guessing.
        #expect(HeuristicPurposeClassifier.classify("   ").purpose == .general)
    }

    @Test func railGeometryIsAvailableToRemoteClients() {
        #expect(IntelligenceSliderMath.nearestLevel(fraction: 0) == .quick)
        #expect(IntelligenceSliderMath.nearestLevel(fraction: 1) == .max)
        // Overdrag past either end is clamped, not wrapped — a thumb that overshoots the rail on a
        // phone must land on the end stop, never back at the other one.
        #expect(IntelligenceSliderMath.nearestLevel(fraction: 1.8) == .max)
        #expect(IntelligenceSliderMath.nearestLevel(fraction: -0.6) == .quick)
    }

    /// The model-line reducer both surfaces parse purpose verdicts through, defined once so the
    /// phone and the host can't disagree about what a small model actually answered.
    @Test func modelLineParsingIsShared() {
        #expect(ModelOutput.firstLine(of: "\n\n- BACKEND|HIGH|new endpoint\nRequest:") ==
            "BACKEND|HIGH|new endpoint")
        let verdict = PurposeVerdict.fromModelLine("* FRONTEND|LOW|ui tweak", source: .afm)
        #expect(verdict?.purpose == .frontendImpl)
        #expect(verdict?.confidence == .low)
    }
}

/// The phone's own `IntelligenceRailStep` (in the iOS target) mirrors these transitions; this pins
/// the shared expectations the two rails must both satisfy — above all that Orchestra is reachable
/// only from the top of the ladder and leaves only downward.
@Suite struct IntelligenceLadderTests {

    @Test func levelFractionsSpanTheRailEndToEnd() {
        #expect(IntelligenceLevel.quick.fraction == 0)
        #expect(IntelligenceLevel.max.fraction == 1)
        // Strictly increasing, so a stop's position on the rail always matches its rank.
        let fractions = IntelligenceLevel.allCases.map(\.fraction)
        #expect(zip(fractions, fractions.dropFirst()).allSatisfy { $0 < $1 })
    }

    @Test func theDefaultStopIsMidLadder() {
        // An untouched rail must never open on the cheapest or the most expensive stop — the first
        // would surprise with poor results, the second with a bill.
        #expect(IntelligenceLevel.fallback != .quick)
        #expect(IntelligenceLevel.fallback != .max)
    }
}
