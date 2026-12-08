import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import Testing

@testable import HydrangeadCore

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

private let providerNames = ["claude", "codex", "grok"]

@Suite struct HydrangeadCredentialStoreTests {
    @Test("a credential is a 0600 file in a 0700 directory, replaced atomically, with no temporary left")
    func writes() throws {
        let directory = CredentialFixtures.temporaryDirectory().appendingPathComponent("secrets")
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let store = HydrangeadCredentialStore(directory: directory)
        #expect(store.read(.codexAuth) == nil)
        try store.write("{\"a\":1}", kind: .codexAuth)
        try store.write("{\"a\":2}", kind: .codexAuth)
        #expect(store.read(.codexAuth) == "{\"a\":2}")
        #expect(store.credentialURL(.codexAuth).lastPathComponent == "credential.codex-auth")
        func mode(_ url: URL) throws -> Int {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return (attributes[.posixPermissions] as? Int ?? 0) & 0o777
        }
        #expect(try mode(store.credentialURL(.codexAuth)) == 0o600)
        #expect(try mode(directory) == 0o700)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(names == ["credential.codex-auth"])
    }

}

@Suite struct HydrangeadOAuthRefreshTests {
    struct Harness {
        let directory: URL
        let store: HydrangeadCredentialStore
        let clock: TestClock
        let transport: ScriptedTransport
        let provider: HydrangeadLoginProvider
        let oauth: HydrangeadOAuthCredentials

        init(
            _ name: String, delayNanoseconds: UInt64 = 0, refreshAfter: TimeInterval = 3600,
            seeded: Bool = true
        ) throws {
            directory = CredentialFixtures.temporaryDirectory()
            store = HydrangeadCredentialStore(directory: directory)
            clock = TestClock()
            transport = ScriptedTransport(delayNanoseconds: delayNanoseconds)
            provider = try CredentialFixtures.provider(name)
            let clock = clock
            oauth = HydrangeadOAuthCredentials(
                store: store, providers: [provider], transport: transport.transport,
                refreshAfter: refreshAfter, retryBackoff: 60, now: { clock.now }, log: { _ in })
            if seeded { try CredentialFixtures.seed(store, provider, at: clock.now) }
        }

        func respond(access: String, refresh: String?) {
            transport.enqueue(
                200,
                CredentialFixtures.tokenResponse(
                    access: CredentialFixtures.accessToken(provider.name, access), refresh: refresh))
        }

        func cleanup() { try? FileManager.default.removeItem(at: directory) }
    }

    @Test("a rejected refresh token marks the kind as needing login, and the port serves nothing", arguments: providerNames)
    func invalidGrant(name: String) async throws {
        let h = try Harness(name)
        defer { h.cleanup() }
        h.transport.enqueue(400, Data(#"{"error":"invalid_grant"}"#.utf8))
        h.clock.advance(4000)
        guard case .needsLogin = await h.oauth.ensureFresh(h.provider.kind) else {
            Issue.record("a 400 on the refresh grant is a dead lineage")
            return
        }
        let status = try #require(h.store.status(h.provider.kind))
        #expect(status.state == .needsLogin && status.detail?.contains("rejected") == true)
        #expect(await h.oauth.credential(for: h.provider.kind) == nil)
        // The login stays on disk for the operator; no further request is made for it.
        #expect(h.store.read(h.provider.kind) != nil)
        h.clock.advance(7200)
        guard case .needsLogin = await h.oauth.ensureFresh(h.provider.kind) else {
            Issue.record("the mark persists")
            return
        }
        #expect(h.transport.requests.count == 1)

        let port = HydrangeadCredentialPort(directory: h.directory, oauth: h.oauth)
        for backend in [BackendID.claudeCode, .codex, .grok] {
            #expect(try await port.agentEnvironment(for: backend, placement: .host).isEmpty)
        }

        // A credential file written after the rejection is a new login and is tried again.
        let written = h.clock.now.addingTimeInterval(10_000)
        try FileManager.default.setAttributes(
            [.modificationDate: written], ofItemAtPath: h.store.credentialURL(h.provider.kind).path)
        h.respond(access: "2", refresh: "refresh-2")
        h.clock.advance(20_000)
        #expect(await h.oauth.ensureFresh(h.provider.kind) == .refreshed)
    }

    @Test("callers that arrive while a refresh is in flight share it: a rotating token is spent once")
    func singleFlight() async throws {
        let h = try Harness("codex", delayNanoseconds: 150_000_000)
        defer { h.cleanup() }
        h.respond(access: "1", refresh: "refresh-1")
        h.clock.advance(4000)
        async let first = h.oauth.ensureFresh(h.provider.kind)
        async let second = h.oauth.ensureFresh(h.provider.kind)
        async let third = h.oauth.credential(for: h.provider.kind)
        let outcomes = await (first, second)
        #expect(outcomes.0 == .refreshed && outcomes.1 == .refreshed)
        #expect(await third != nil)
        #expect(h.transport.requests.count == 1)
    }

}

@Suite struct HydrangeadCredentialPortOAuthTests {
    private func port(_ directory: URL, _ transport: ScriptedTransport = ScriptedTransport())
        -> (HydrangeadCredentialPort, HydrangeadCredentialStore)
    {
        let store = HydrangeadCredentialStore(directory: directory)
        let oauth = HydrangeadOAuthCredentials(
            store: store, transport: transport.transport, log: { _ in })
        return (HydrangeadCredentialPort(directory: directory, oauth: oauth), store)
    }

    @Test("in a session container, Codex and Grok are pointed at the session's mounted home, and a stored key still outranks it")
    func containerHomes() async throws {
        let directory = CredentialFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (port, store) = port(directory)
        let oauth = try #require(port.oauth)
        let placement = HydrangeadSessionPlacement(
            configuration: HydrangeadConfiguration(
                stateDirectory: directory.path,
                runtimeDirectory: directory.appendingPathComponent("run").path),
            credentialHome: { kind, session in await oauth.home(for: kind, session: session) })
        func spec(_ backend: BackendID, _ id: String) async -> ContainerSpec {
            let session = SessionID(rawValue: id)
            return placement.containerSpec(
                for: session, worktree: "/w", backend: backend,
                home: await placement.credentialHome(for: backend, session: session))
        }
        for (name, backend, variable, kind, key, keyVariable) in [
            ("codex", BackendID.codexExec, "CODEX_HOME", CredentialKind.codexAuth, CredentialKind.openAIAPIKey, "OPENAI_API_KEY"),
            ("codex", .codex, "CODEX_HOME", .codexAuth, .openAIAPIKey, "OPENAI_API_KEY"),
            ("grok", .grok, "GROK_HOME", .grokAuth, .xaiAPIKey, "XAI_API_KEY"),
        ] {
            try CredentialFixtures.seed(store, try CredentialFixtures.provider(name))
            let container = await spec(backend, "S-\(backend.rawValue)")
            let guest = HydrangeadSessionPlacement.credentialHomeGuestPath(kind)
            #expect(guest == "/run/hydrangea/credentials/\(kind.rawValue)")
            let env = try await port.agentEnvironment(for: backend, placement: .container(container))
            #expect(env == [variable: guest])
            // The mount behind the guest path is the session's home with the stored login in it.
            let mount = try #require(container.mounts.first { $0.container == guest })
            #expect(!mount.readOnly)
            #expect(
                try String(contentsOfFile: mount.host + "/auth.json", encoding: .utf8) == store.read(kind))
            // A container with no such mount (created before the login) gets nothing.
            #expect(
                try await port.agentEnvironment(
                    for: backend, placement: CredentialFixtures.containerPlacement
                ).isEmpty)
            // A stored API key outranks the login, as in the CLI.
            try Data("sk-\(name)\n".utf8).write(to: store.credentialURL(key))
            #expect(
                try await port.agentEnvironment(for: backend, placement: .container(container))
                    == [keyVariable: "sk-\(name)"])
            try FileManager.default.removeItem(at: store.credentialURL(key))
            // A login that needs a new sign-in is served as nothing.
            try store.setStatus(
                .init(
                    state: .needsLogin, refreshedAt: nil,
                    attemptedAt: Date().timeIntervalSince1970 + 3600, detail: "rejected"),
                kind: kind)
            #expect(
                try await port.agentEnvironment(for: backend, placement: .container(container))
                    .isEmpty)
            store.remove(kind)
        }
        // A Claude session's container mounts no home, and its token travels as before.
        try CredentialFixtures.seed(store, try CredentialFixtures.provider("claude"), access: "box")
        let claude = await spec(.claudeCode, "S-claude")
        #expect(claude.mounts.count == 1)
        #expect(
            try await port.agentEnvironment(for: .claudeCode, placement: .container(claude))
                == ["CLAUDE_CODE_OAUTH_TOKEN": "access-box"])
        // A Codex run in a Grok session's container is not pointed at Grok's home.
        try CredentialFixtures.seed(store, try CredentialFixtures.provider("grok"))
        let grok = await spec(.grok, "S-grok-only")
        #expect(
            try await port.agentEnvironment(for: .codexExec, placement: .container(grok)).isEmpty)
    }

}

extension HydrangeadOAuthRefreshTests {
}

extension HydrangeadOAuthRefreshTests {
}
