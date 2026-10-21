import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import Testing

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The kit's provider-neutral sign-in driver (A2 P10): one round-trip over a host transport, with
/// every failure classified the way the hosts' brokers already treat it.
@Suite struct AgentLoginFlowTests {
    private struct Codec: AgentCredentialFileCodec {
        var homeRelativePath: String { ".fake/auth.json" }
        func isValidLogin(_ json: String) -> Bool { json.hasPrefix("login:") }
        func freshness(_ json: String) -> Double? { nil }
        func shouldReplace(candidate: String, current: String?) -> Bool { current == nil }
        func refreshToken(_ json: String) -> String? { nil }
    }

    /// A flow whose credential is `login:<body>` and whose rejected refresh is HTTP 401 only.
    private struct Flow: AgentLoginFlow {
        var credentialKind: CredentialKind { CredentialKind(rawValue: "fake") }
        var redirect: AgentLoginRedirect {
            AgentLoginRedirect(loopbackHost: "127.0.0.1", loopbackPath: "/cb")
        }
        var credentialFile: any AgentCredentialFileCodec { Codec() }
        func makePKCE() -> AgentLoginPKCE {
            AgentLoginPKCE(verifier: "v", challenge: "c", state: "s")
        }
        func authorizationURL(pkce: AgentLoginPKCE, redirectURI: String) -> URL {
            URL(string: "https://example.invalid/authorize?state=\(pkce.state)")!
        }
        func exchangeRequest(code: String, pkce: AgentLoginPKCE, redirectURI: String) throws
            -> URLRequest
        {
            guard code != "forged" else { throw AgentLoginError.stateMismatch }
            return URLRequest(url: URL(string: "https://example.invalid/token")!)
        }
        func decodeExchange(_ body: Data, now: Date) -> String? {
            let text = String(decoding: body, as: UTF8.self)
            return text == "garbled" ? nil : "login:\(text)"
        }
        func refreshRequest(refreshToken: String) throws -> URLRequest {
            URLRequest(url: URL(string: "https://example.invalid/token")!)
        }
        func decodeRefresh(_ body: Data, now: Date, refreshToken: String) -> String? {
            decodeExchange(body, now: now)
        }
        func refreshRejected(status: Int) -> Bool { status == 401 }
    }

    private func transport(status: Int, body: String) -> AgentLoginTransport {
        { request in
            (Data(body.utf8), HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    private let pkce = AgentLoginPKCE(verifier: "v", challenge: "c", state: "s")

    @Test func anExchangeDecodesASuccessfulResponse() async throws {
        let json = try await Flow().exchange(
            code: "c", pkce: pkce, redirectURI: "r",
            transport: transport(status: 200, body: "ok"), now: Date())
        #expect(json == "login:ok")
        #expect(Flow().credentialFile.isValidLogin(json))
    }

    @Test func anExchangeClassifiesEveryFailure() async {
        await #expect(throws: AgentLoginError.stateMismatch) {
            _ = try await Flow().exchange(
                code: "forged", pkce: pkce, redirectURI: "r",
                transport: transport(status: 200, body: "ok"), now: Date())
        }
        await #expect(throws: AgentLoginError.httpStatus(400, "bad")) {
            _ = try await Flow().exchange(
                code: "c", pkce: pkce, redirectURI: "r",
                transport: transport(status: 400, body: "bad"), now: Date())
        }
        await #expect(throws: AgentLoginError.malformedResponse) {
            _ = try await Flow().exchange(
                code: "c", pkce: pkce, redirectURI: "r",
                transport: transport(status: 200, body: "garbled"), now: Date())
        }
        struct Offline: Error {}
        await #expect(throws: AgentLoginError.self) {
            _ = try await Flow().exchange(
                code: "c", pkce: pkce, redirectURI: "r",
                transport: { _ in throw Offline() }, now: Date())
        }
    }

    @Test func aRefreshTellsADeadLineageFromATransientFailure() async {
        let flow = Flow()
        #expect(await flow.refresh(
            refreshToken: "r", transport: transport(status: 200, body: "new"), now: Date())
            == .refreshed("login:new"))
        #expect(await flow.refresh(
            refreshToken: "r", transport: transport(status: 401, body: "revoked"), now: Date())
            == .invalidGrant)
        #expect(await flow.refresh(
            refreshToken: "r", transport: transport(status: 400, body: "bad"), now: Date())
            == .transientFailure)
        #expect(await flow.refresh(
            refreshToken: "r", transport: transport(status: 503, body: "later"), now: Date())
            == .transientFailure)
        #expect(await flow.refresh(
            refreshToken: "r", transport: transport(status: 200, body: "garbled"), now: Date())
            == .transientFailure)
    }

    @Test func theLoopbackURIUsesTheRegisteredHostAndPath() {
        #expect(Flow().redirect.loopbackURI(port: 5150) == "http://127.0.0.1:5150/cb")
        #expect(Flow().redirect.fixedPort == nil)
        #expect(Flow().redirect.pasteRedirectURI == nil)
    }

    @Test func manifestsCompareByTheirLoginCredentialKind() {
        let plain = AgentPluginManifest(name: "fake", backends: [.acp])
        let withLogin = AgentPluginManifest(name: "fake", backends: [.acp], loginFlow: Flow())
        #expect(plain.loginFlow == nil)
        #expect(withLogin.loginFlow?.credentialKind.rawValue == "fake")
        #expect(plain != withLogin)
        #expect(withLogin == AgentPluginManifest(name: "fake", backends: [.acp], loginFlow: Flow()))
    }
}
