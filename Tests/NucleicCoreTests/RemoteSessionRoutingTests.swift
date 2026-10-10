import Foundation
import Testing
import HydrangeaMesh

@testable import NucleicCore
@testable import HydrangeaProtocol

/// A mirrored (mesh) chat's routing provenance must survive the wire → `Session` projection.
///
/// `model`/`effort` are only the *result* of a route; the composer's Intelligence rail seeds from
/// the level and purpose that produced them. Dropping those two fields made a mirrored chat's rail
/// guess its stop by matching the pair back through the route table — several stops legitimately
/// share a model, so it guessed wrong — and made every remote chat read as a manual pin, since
/// "no recorded purpose" is exactly how a hand-pinned model is encoded.
@MainActor
@Suite struct RemoteSessionRoutingTests {
    private func summary(
        routedLevel: Int?, routedPurpose: String?, model: String? = "claude-opus-5-5",
        effort: String? = "high"
    ) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: "s1"), projectID: "p1", projectName: "ProjA",
            backend: .claudeCode, status: .idle, title: "auth-refactor", branch: "nucleic/auth",
            lastSeq: 7, diffStat: nil, model: model, effort: effort,
            routedLevel: routedLevel, routedPurpose: routedPurpose,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    @Test func wireSummaryCarriesRoutingProvenance() {
        let session = AppStore.remoteSession(
            from: summary(
                routedLevel: IntelligenceLevel.deep.rawValue,
                routedPurpose: PromptPurpose.backendImpl.rawValue))
        #expect(session.routedLevel == IntelligenceLevel.deep.rawValue)
        #expect(session.routedPurpose == PromptPurpose.backendImpl.rawValue)
        // The pair the level resolved to still comes across unchanged.
        #expect(session.model == "claude-opus-5-5")
        #expect(session.effort == "high")
    }

    /// A chat the owner never routed (started before routing, or with a model pinned by hand)
    /// projects as unrouted here too — the rail then falls back to matching the pair, which is the
    /// intended behavior for exactly that case and no other.
    @Test func unroutedRemoteChatStaysUnrouted() {
        let session = AppStore.remoteSession(from: summary(routedLevel: nil, routedPurpose: nil))
        #expect(session.routedLevel == nil)
        #expect(session.routedPurpose == nil)
    }
}
