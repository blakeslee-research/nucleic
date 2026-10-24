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

    @Test("a client with a hosted paste page is asked for the code; the rest for the address the browser was sent to")
    func begin() throws {
        let claude = try Harness("claude")
        let codex = try Harness("codex")
        let grok = try Harness("grok")
        defer { [claude, codex, grok].forEach { $0.cleanup() } }

        let hosted = claude.login.begin(provider: claude.provider)
        #expect(hosted.paste == .code)
        #expect(hosted.redirectURI == claude.provider.flow.redirect.pasteRedirectURI)
        #expect(hosted.authorizationURL.absoluteString.contains("code_challenge=\(hosted.pkce.challenge)"))
        #expect(hosted.authorizationURL.absoluteString.contains("state=\(hosted.pkce.state)"))

        // The client that pins one redirect is sent there whatever port is asked for.
        let pinned = codex.login.begin(provider: codex.provider, redirectPort: 9999)
        let port = try #require(codex.provider.flow.redirect.fixedPort)
        #expect(pinned.redirectURI == codex.provider.flow.redirect.loopbackURI(port: port))
        #expect(pinned.paste == .redirectAddress(pinned.redirectURI))

        let free = grok.login.begin(provider: grok.provider, redirectPort: 4242)
        #expect(free.redirectURI == grok.provider.flow.redirect.loopbackURI(port: 4242))
        let random = grok.login.begin(provider: grok.provider)
        #expect(random.redirectURI.contains(":"))
        #expect(random.pkce != free.pkce)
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

    @Test("a bare code is accepted, and so is the bare query")
    func bareCode() async throws {
        let h = try Harness("grok")
        defer { h.cleanup() }
        let attempt = h.login.begin(provider: h.provider)
        h.token()
        try await h.login.complete(attempt, pasted: "BARE-CODE")
        #expect(h.transport.body(0).contains("BARE-CODE"))

        let again = h.login.begin(provider: h.provider)
        h.token(refresh: "refresh-2")
        try await h.login.complete(again, pasted: "code=QUERY-CODE&state=\(again.pkce.state)")
        #expect(h.transport.body(1).contains("QUERY-CODE"))
    }

    @Test("Claude's page shows code#state; the state must be the attempt's own")
    func claudePaste() async throws {
        let h = try Harness("claude")
        defer { h.cleanup() }
        let attempt = h.login.begin(provider: h.provider)
        await #expect(throws: HydrangeadLogin.Failure.stateMismatch) {
            try await h.login.complete(attempt, pasted: "CODE#some-other-state")
        }
        #expect(h.transport.requests.isEmpty)
        h.token()
        try await h.login.complete(attempt, pasted: "CODE#\(attempt.pkce.state)")
        #expect(h.transport.requests.count == 1)
        #expect(h.store.read(h.provider.kind) != nil)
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

    @Test("a token server that refuses the exchange stores nothing", arguments: providerNames)
    func exchangeRefused(name: String) async throws {
        let h = try Harness(name)
        defer { h.cleanup() }
        let attempt = h.login.begin(provider: h.provider)
        h.transport.enqueue(400, Data(#"{"error":"invalid_grant","error_description":"expired code"}"#.utf8))
        do {
            try await h.login.complete(attempt, pasted: "CODE")
            Issue.record("a refused exchange completed")
        } catch let failure as HydrangeadLogin.Failure {
            guard case .exchange(let why) = failure else {
                Issue.record("expected an exchange failure, got \(failure)")
                return
            }
            // The message names the status, never the server's body or any token.
            #expect(why.contains("400") && !why.contains("expired code"))
        }
        #expect(h.store.read(h.provider.kind) == nil && h.store.status(h.provider.kind) == nil)

        h.transport.enqueue(200, Data("{}".utf8))
        await #expect(throws: HydrangeadLogin.Failure.self) {
            try await h.login.complete(attempt, pasted: "CODE")
        }
        #expect(h.store.read(h.provider.kind) == nil)
    }

    @Test("a new sign-in clears a login marked as needing one, and the CLI's stale copy")
    func clearsNeedsLogin() async throws {
        let h = try Harness("codex")
        defer { h.cleanup() }
        try CredentialFixtures.seed(h.store, h.provider)
        try h.store.setStatus(.init(state: .needsLogin, detail: "rejected"), kind: h.provider.kind)
        try HydrangeadCredentialStore.writeSecret(
            Data("stale".utf8), to: h.store.homeDirectory(h.provider.kind).appendingPathComponent("auth.json"))
        let attempt = h.login.begin(provider: h.provider)
        h.token(refresh: "refresh-fresh")
        try await h.login.complete(attempt, pasted: "CODE")
        #expect(h.store.status(h.provider.kind)?.state == .signedIn)
        #expect(!FileManager.default.fileExists(atPath: h.store.homeDirectory(h.provider.kind).appendingPathComponent("auth.json").path))
    }

    @Test("the pasted text parser reads addresses, queries and codes")
    func parser() throws {
        func code(_ pasted: String) throws -> String {
            try HydrangeadLogin.code(from: pasted, expectedState: "S")
        }
        #expect(try code("http://localhost:1455/auth/callback?code=a%2Bb&state=S") == "a+b")
        #expect(try code("http://127.0.0.1:1/callback?state=S&code=x#fragment") == "x")
        #expect(try code("?code=y") == "y")
        #expect(try code("plain-code") == "plain-code")
        #expect(try code("c#S") == "c#S")
        #expect(throws: HydrangeadLogin.Failure.missingCode) { _ = try code("http://localhost:1455/auth/callback") }
    }
}

@Suite struct HydrangeadLoginTransportTests {
    @Test("the override replaces the origin of a request and keeps its path, query and body")
    func redirected() throws {
        var request = URLRequest(url: URL(string: "https://auth.example.com/oauth/token?x=1")!)
        request.httpMethod = "POST"
        request.httpBody = Data("body".utf8)
        let moved = HydrangeadLoginTransport.redirected(request, to: "http://127.0.0.1:8123")
        #expect(moved.url?.absoluteString == "http://127.0.0.1:8123/oauth/token?x=1")
        #expect(moved.httpMethod == "POST" && moved.httpBody == Data("body".utf8))
        // An origin with no host leaves the request alone.
        #expect(HydrangeadLoginTransport.redirected(request, to: "nonsense").url == request.url)
    }

    @Test("a sign-in and a refresh go over real HTTP to the token endpoint the override names", arguments: providerNames)
    func overTheWire(name: String) async throws {
        let provider = try CredentialFixtures.provider(name)
        let access = CredentialFixtures.accessToken(name, "wire")
        let server = try FakeTokenServer { request in
            if request.body.contains("refresh_token") && request.body.contains("rejected-token") {
                return (400, #"{"error":"invalid_grant"}"#)
            }
            let response = CredentialFixtures.tokenResponse(access: access, refresh: "wire-refresh")
            return (200, String(decoding: response, as: UTF8.self))
        }
        defer { server.stop() }
        let directory = CredentialFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HydrangeadCredentialStore(directory: directory)
        let transport = HydrangeadLoginTransport.live(endpointOverride: server.origin)

        let login = HydrangeadLogin(store: store, transport: transport)
        let attempt = login.begin(provider: provider, redirectPort: 6001)
        try await login.complete(
            attempt, pasted: "\(attempt.redirectURI)?code=WIRE-CODE&state=\(attempt.pkce.state)")
        let exchange = try #require(server.requests.first)
        #expect(exchange.method == "POST" && exchange.body.contains("WIRE-CODE"))
        #expect(exchange.body.contains(attempt.pkce.verifier))
        let stored = try #require(store.read(provider.kind))
        #expect(provider.flow.credentialFile.refreshToken(stored) == "wire-refresh")

        // The same transport carries the refresh, and a rejection is a dead lineage.
        let oauth = HydrangeadOAuthCredentials(
            store: store, providers: [provider], transport: transport, refreshAfter: 0.001,
            retryBackoff: 0, log: { _ in })
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(await oauth.ensureFresh(provider.kind) == .refreshed)
        #expect(server.requests.count == 2)
        #expect(server.requests[1].body.contains("wire-refresh"))

        try store.write(
            try CredentialFixtures.login(provider, access: "x", refresh: "rejected-token", at: Date()),
            kind: provider.kind)
        try store.setStatus(.init(state: .signedIn, refreshedAt: 0), kind: provider.kind)
        guard case .needsLogin = await oauth.ensureFresh(provider.kind) else {
            Issue.record("a 400 from the endpoint is a rejected refresh token")
            return
        }
        #expect(store.status(provider.kind)?.state == .needsLogin)
    }

    @Test("a server that is not there is a transient failure for a refresh and an error for a sign-in")
    func unreachable() async throws {
        let server = try FakeTokenServer { _ in (200, "{}") }
        let origin = server.origin
        server.stop()
        let provider = try CredentialFixtures.provider("codex")
        let directory = CredentialFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HydrangeadCredentialStore(directory: directory)
        try CredentialFixtures.seed(store, provider, at: Date(timeIntervalSince1970: 0))
        let oauth = HydrangeadOAuthCredentials(
            store: store, providers: [provider],
            transport: HydrangeadLoginTransport.live(endpointOverride: origin), log: { _ in })
        guard case .failed = await oauth.ensureFresh(provider.kind) else {
            Issue.record("an unreachable endpoint is transient")
            return
        }
        #expect(store.status(provider.kind)?.state == .signedIn)
        let login = HydrangeadLogin(
            store: store, transport: HydrangeadLoginTransport.live(endpointOverride: origin))
        await #expect(throws: HydrangeadLogin.Failure.self) {
            try await login.complete(login.begin(provider: provider), pasted: "CODE")
        }
    }
}

extension HydrangeadLoginTests {
    @Test("a new sign-in removes only the daemon home's login, leaving the session homes a running container mounts")
    func keepsSessionHomes() async throws {
        let h = try Harness("codex")
        defer { h.cleanup() }
        try CredentialFixtures.seed(h.store, h.provider)
        let oauth = HydrangeadOAuthCredentials(store: h.store, transport: h.transport.transport, log: { _ in })
        let daemonHome = try #require(await oauth.home(for: h.provider.kind))
        let session = try #require(await oauth.home(for: h.provider.kind, session: SessionID(rawValue: "S-run")))
        let attempt = h.login.begin(provider: h.provider)
        h.token(refresh: "refresh-fresh")
        try await h.login.complete(attempt, pasted: "CODE")
        #expect(!FileManager.default.fileExists(atPath: daemonHome.appendingPathComponent("auth.json").path))
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: session.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        #expect(FileManager.default.fileExists(atPath: session.appendingPathComponent("auth.json").path))
        // The next pass hands the new login to the session home.
        let stored = try #require(h.store.read(h.provider.kind))
        #expect(await oauth.home(for: h.provider.kind, session: SessionID(rawValue: "S-run")) == session)
        #expect(HydrangeadCredentialStore.text(at: session.appendingPathComponent("auth.json")) == stored)
    }
}
