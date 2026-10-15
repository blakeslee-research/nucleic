import Foundation
import HydrangeaProtocol
import HydrangeaTestSupport
import Testing

@testable import HydrangeaRuntime

/// `HydrangeaCredentialPort.secret(_:)` (platform plan A2, P8) is a defaulted requirement: a host
/// that stores no API keys answers nil for every kind, and a host that does is reached through the
/// existential a plugin holds.
@Suite struct CredentialSecretDefaultTests {
    private struct Keyed: HydrangeaCredentialPort {
        func freshAccessToken(_ kind: CredentialKind) async -> String? { nil }
        func agentEnvironment(for backend: BackendID, placement: WorkspacePlacement) async throws
            -> [String: String]
        { [:] }
        func subscriptionPlan(_ kind: CredentialKind) async -> String? { nil }
        func secret(_ kind: CredentialKind) async -> String? {
            kind == .openAIAPIKey ? "from-host" : nil
        }
    }

    @Test func theDefaultIsNilForEveryKind() async {
        let port: any HydrangeaCredentialPort = FakeCredentialPort(
            tokens: [.claudeOAuth: "t"], plans: [.codexAuth: "pro"])
        for kind in [
            CredentialKind.openAIAPIKey, .xaiAPIKey, .anthropicAPIKey, .claudeOAuth, .codexAuth,
        ] {
            #expect(await port.secret(kind) == nil, "\(kind.rawValue)")
        }
    }

    @Test func anOverrideIsReachedThroughTheExistential() async {
        let port: any HydrangeaCredentialPort = Keyed()
        #expect(await port.secret(.openAIAPIKey) == "from-host")
        #expect(await port.secret(.xaiAPIKey) == nil)
    }
}
