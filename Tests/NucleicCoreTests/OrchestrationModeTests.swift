import Foundation
import Testing

@testable import NucleicCore

@Suite("Ultracode orchestration mode")
struct OrchestrationModeTests {
    @Test func detectsUltracodeSentinel() {
        #expect(OrchestrationMode.isUltracode("ultracode"))
        #expect(OrchestrationMode.isUltracode("  Ultracode  "))  // trimmed, case-insensitive
        #expect(!OrchestrationMode.isUltracode("xhigh"))
        #expect(!OrchestrationMode.isUltracode("high"))
        #expect(!OrchestrationMode.isUltracode(nil))
    }

    @Test func resolvesUltracodeToXhigh() {
        // The sentinel never reaches a backend verbatim — it maps to its real effort level.
        #expect(OrchestrationMode.resolvedEffort("ultracode") == "xhigh")
        #expect(OrchestrationMode.resolvedEffort("Ultracode") == "xhigh")
    }

    @Test func passesThroughRealEffortLevels() {
        for level in ["low", "medium", "high", "xhigh", "max"] {
            #expect(OrchestrationMode.resolvedEffort(level) == level)
        }
        #expect(OrchestrationMode.resolvedEffort(nil) == nil)
    }

    @Test func appendsConsentOnlyInUltracode() {
        // Off: nothing to append when there's no environment guidance either.
        #expect(OrchestrationMode.combinedSystemPrompt(environment: nil, effort: "high") == nil)
        // On: the consent text is appended.
        let consentOnly = OrchestrationMode.combinedSystemPrompt(environment: nil, effort: "ultracode")
        #expect(consentOnly == OrchestrationMode.consentPrompt)
    }

    @Test func mergesEnvironmentGuidanceWithConsent() {
        let environment = "Build environment: you are running inside a Linux container."
        // Not ultracode → only the environment guidance survives.
        #expect(
            OrchestrationMode.combinedSystemPrompt(environment: environment, effort: "max") == environment)
        // Ultracode → both, environment first, consent as its own paragraph.
        let merged = OrchestrationMode.combinedSystemPrompt(environment: environment, effort: "ultracode")
        #expect(merged == environment + "\n\n" + OrchestrationMode.consentPrompt)
    }

    @Test func consentMentionsStandingFanOut() {
        // The contract that makes ultracode work: standing consent to fan out to subagents.
        let consent = OrchestrationMode.consentPrompt.lowercased()
        #expect(consent.contains("standing consent"))
        #expect(consent.contains("subagent"))
    }
}
