import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import Testing

@testable import HydrangeadCore

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private let providerNames = ["claude", "codex", "grok"]

@Suite struct HydrangeadLoginTests {
    struct Harness {
        let directory: URL
        let store: HydrangeadCredentialStore
        let transport: ScriptedTransport
        let login: HydrangeadLogin
        let provider: HydrangeadLoginProvider

        init(_ name: String) throws {
            directory = CredentialFixtures.temporaryDirectory()
            store = HydrangeadCredentialStore(directory: directory)
            transport = ScriptedTransport()
            login = HydrangeadLogin(store: store, transport: transport.transport)
            provider = try CredentialFixtures.provider(name)
        }

        func token(_ access: String = "signed-in", refresh: String? = "refresh-new") {
            transport.enqueue(
                200,
                CredentialFixtures.tokenResponse(
                    access: CredentialFixtures.accessToken(provider.name, access), refresh: refresh))
        }

        func cleanup() { try? FileManager.default.removeItem(at: directory) }
    }

    @Test("pasting the redirect address completes the sign-in and stores a login the provider's CLI would use", arguments: ["codex", "grok"])
    func pasteAddress(name: String) async throws {
        let h = try Harness(name)
        defer { h.cleanup() }
        let attempt = h.login.begin(provider: h.provider, redirectPort: 5151)
        h.token()
        let pasted = "\(attempt.redirectURI)?code=THE-CODE&state=\(attempt.pkce.state)"
        let kind = try await h.login.complete(attempt, pasted: "  \(pasted)\n")
        #expect(kind == h.provider.kind)

        // One exchange went out, carrying the code, the verifier and the redirect it was made with.
        #expect(h.transport.requests.count == 1)
        let body = h.transport.body(0)
        #expect(body.contains("THE-CODE") && body.contains(attempt.pkce.verifier))
        #expect(body.contains("redirect_uri"))
        let stored = try #require(h.store.read(kind))
        let codec = h.provider.flow.credentialFile
        #expect(codec.isValidLogin(stored) && codec.refreshToken(stored) == "refresh-new")
        let status = try #require(h.store.status(kind))
        #expect(status.state == .signedIn && status.refreshedAt != nil)
    }

    @Test("an address from another attempt, a refused sign-in and an empty paste are refused before anything is sent")
    func refusals() async throws {
        let h = try Harness("codex")
        defer { h.cleanup() }
        let attempt = h.login.begin(provider: h.provider)
        await #expect(throws: HydrangeadLogin.Failure.stateMismatch) {
            try await h.login.complete(attempt, pasted: "\(attempt.redirectURI)?code=C&state=other")
        }
        await #expect(throws: HydrangeadLogin.Failure.denied("The user cancelled")) {
            try await h.login.complete(
                attempt,
                pasted: "\(attempt.redirectURI)?error=access_denied&error_description=The%20user%20cancelled")
        }
        await #expect(throws: HydrangeadLogin.Failure.missingCode) {
            try await h.login.complete(attempt, pasted: "\(attempt.redirectURI)?state=\(attempt.pkce.state)")
        }
        await #expect(throws: HydrangeadLogin.Failure.missingCode) {
            try await h.login.complete(attempt, pasted: "   \n")
        }
        #expect(h.transport.requests.isEmpty && h.store.read(h.provider.kind) == nil)
    }

}

extension HydrangeadLoginTests {
}
