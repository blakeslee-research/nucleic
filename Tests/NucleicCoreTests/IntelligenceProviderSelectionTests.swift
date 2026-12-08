import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// Settings › Agents › Intelligence › Providers as a multi-select: any combination of providers,
/// stored under the original single-provider key so existing choices and older mesh peers carry over.
@Suite struct IntelligenceProviderSelectionTests {
    private let fallback = (model: "claude-opus-5-5", effort: "high")
    private let allLanes: Set<BackendID> = [.claudeCode, .codex, .antigravity, .grok]

    @Test func storageRoundTripsAndReadsTheLegacySingleValue() {
        // A value written by the single-provider picker.
        #expect(IntelligenceProviderSelection.parse("claudeCode") == [.claudeCode])
        #expect(IntelligenceProviderSelection.parse("") == [])
        #expect(IntelligenceProviderSelection.parse(nil) == [])
        let pair: Set<BackendID> = [.claudeCode, .antigravity]
        #expect(IntelligenceProviderSelection.format(pair) == "claudeCode,antigravity")
        #expect(IntelligenceProviderSelection.parse(IntelligenceProviderSelection.format(pair)) == pair)
        // Unknown and non-routed values are ignored; codexExec counts as OpenAI.
        #expect(IntelligenceProviderSelection.parse("codexExec, opencode,bogus") == [.codex])
        // Every provider is the same as "Any connected", stored empty.
        #expect(IntelligenceProviderSelection.format(Set(IntelligenceProviderSelection.selectable)) == "")
    }

    @Test func summaryNamesTheChosenProviders() {
        #expect(IntelligenceProviderSelection.summary([]) == "Any connected")
        #expect(IntelligenceProviderSelection.summary(Set(IntelligenceProviderSelection.selectable)) == "Any connected")
        #expect(IntelligenceProviderSelection.summary([.antigravity, .claudeCode]) == "Claude, Google")
    }

    /// Claude and Google, never OpenAI or xAI: every route on a fully connected account lands on
    /// one of the two, and both are used somewhere in the grid.
    @Test func anyCombinationRestrictsRoutingToIt() {
        let allowed: Set<BackendID> = [.claudeCode, .antigravity]
        var seen = Set<BackendID>()
        for purpose in PromptPurpose.allCases {
            for level in IntelligenceLevel.allCases {
                let r = IntelligenceRouter.route(
                    purpose: purpose, level: level, connected: allLanes, pinned: allowed, fallback: fallback)
                let backend = BackendID.forModel(r.model)
                #expect(backend.map(allowed.contains) == true, "\(purpose)/\(level) routed \(r.model)")
                if let backend { seen.insert(backend) }
            }
        }
        #expect(seen == allowed)
    }

    /// The quota bypass applies only when every allowed provider is blocked: one exhausted provider
    /// in the selection hands its work to the other, not to a provider the user left out.
    @Test func theQuotaBypassNeedsEveryAllowedProviderBlocked() {
        let allowed: Set<BackendID> = [.claudeCode, .antigravity]
        let oneBlocked = IntelligenceRouter.route(
            purpose: .backendImpl, level: .deep, connected: allLanes, pinned: allowed,
            limits: .init(providers: [.claudeCode]), fallback: fallback)
        #expect(BackendID.forModel(oneBlocked.model) == .antigravity, "routed \(oneBlocked.model)")
        #expect(!oneBlocked.reason.contains("pinned provider is at its usage limit"))

        let bothBlocked = IntelligenceRouter.route(
            purpose: .backendImpl, level: .deep, connected: allLanes, pinned: allowed,
            limits: .init(providers: [.claudeCode, .antigravity]), fallback: fallback)
        #expect(BackendID.forModel(bothBlocked.model) == .codex, "routed \(bothBlocked.model)")
        #expect(bothBlocked.reason.contains("pinned provider is at its usage limit"))
    }

    /// An allowed provider that isn't connected is simply skipped; the rest of the selection routes.
    @Test func anUnconnectedAllowedProviderIsSkipped() {
        let r = IntelligenceRouter.route(
            purpose: .analysis, level: .deep, connected: [.claudeCode, .codex],
            pinned: [.claudeCode, .antigravity], fallback: fallback)
        #expect(r.model == "claude-opus-5-5")
    }
}
