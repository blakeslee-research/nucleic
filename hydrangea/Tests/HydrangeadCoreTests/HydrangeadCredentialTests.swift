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

    @Test("the status file round-trips beside the credential and remove clears both")
    func status() throws {
        let directory = CredentialFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HydrangeadCredentialStore(directory: directory)
        #expect(store.status(.claudeOAuth) == nil)
        let status = HydrangeadCredentialStatus(
            state: .needsLogin, refreshedAt: 10, attemptedAt: 20, detail: "rejected")
        try store.setStatus(status, kind: .claudeOAuth)
        #expect(store.status(.claudeOAuth) == status)
        try store.write("x", kind: .claudeOAuth)
        store.remove(.claudeOAuth)
        #expect(store.read(.claudeOAuth) == nil && store.status(.claudeOAuth) == nil)
    }

    @Test("a directory that cannot be written is reported by prepare before anyone signs in")
    func prepare() throws {
        let directory = CredentialFixtures.temporaryDirectory()
        defer {
            chmod(directory.path, 0o700)
            try? FileManager.default.removeItem(at: directory)
        }
        try HydrangeadCredentialStore(directory: directory.appendingPathComponent("s")).prepare()
        if getuid() != 0 {
            chmod(directory.path, 0o500)
            #expect(throws: HydrangeadCredentialStoreError.self) {
                try HydrangeadCredentialStore(directory: directory.appendingPathComponent("t")).prepare()
            }
        }
    }
}

@Suite struct HydrangeadCredentialCodecTests {
    @Test("each provider's flow makes a login its codec reads back, and the store keeps it byte for byte", arguments: providerNames)
    func roundTrip(name: String) throws {
        let provider = try CredentialFixtures.provider(name)
        let codec = provider.flow.credentialFile
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let json = try CredentialFixtures.login(provider, access: "a", refresh: "r1", at: start)
        #expect(codec.isValidLogin(json))
        #expect(codec.refreshToken(json) == "r1")
        #expect(codec.freshness(json) != nil)

        let directory = CredentialFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HydrangeadCredentialStore(directory: directory)
        try store.write(json, kind: provider.kind)
        #expect(store.read(provider.kind) == json)

        // A later login replaces it under the provider's newest-wins rule; an older one does not.
        let later = try CredentialFixtures.login(
            provider, access: "b", refresh: "r2", at: start.addingTimeInterval(3000))
        #expect(codec.shouldReplace(candidate: later, current: json))
        #expect(!codec.shouldReplace(candidate: json, current: later))
        #expect(!codec.isValidLogin("{}"))
    }

    @Test("the provider constants are the plugins': the daemon's port names none of their endpoints")
    func endpoints() throws {
        for name in providerNames {
            let provider = try CredentialFixtures.provider(name)
            let refresh = try provider.flow.refreshRequest(refreshToken: "t")
            #expect(refresh.url?.host?.isEmpty == false)
            let attempt = HydrangeadLogin(store: HydrangeadCredentialStore(directory: URL(fileURLWithPath: "/nonexistent")))
                .begin(provider: provider)
            #expect(attempt.authorizationURL.host?.isEmpty == false)
        }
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

    @Test("a login that is not due is left alone, and nothing is sent", arguments: providerNames)
    func notDue(name: String) async throws {
        let h = try Harness(name)
        defer { h.cleanup() }
        #expect(await h.oauth.ensureFresh(h.provider.kind) == .current)
        h.clock.advance(3599)
        #expect(await h.oauth.ensureFresh(h.provider.kind) == .current)
        #expect(h.transport.requests.isEmpty)
    }

    @Test("a due login is refreshed through the plugin's flow and the file is rewritten", arguments: providerNames)
    func refreshes(name: String) async throws {
        let h = try Harness(name)
        defer { h.cleanup() }
        h.respond(access: "1", refresh: "refresh-1")
        h.clock.advance(3601)
        #expect(await h.oauth.ensureFresh(h.provider.kind) == .refreshed)

        #expect(h.transport.requests.count == 1)
        let sent = h.transport.requests[0]
        #expect(sent.httpMethod == "POST" && sent.url?.host?.isEmpty == false)
        #expect(h.transport.body(0).contains("refresh-0"))
        let stored = try #require(h.store.read(h.provider.kind))
        let codec = h.provider.flow.credentialFile
        #expect(codec.isValidLogin(stored) && codec.refreshToken(stored) == "refresh-1")
        let status = try #require(h.store.status(h.provider.kind))
        #expect(status.state == .signedIn && status.detail == nil)
        #expect(status.refreshedAt == h.clock.now.timeIntervalSince1970)
        // Not due again until the interval passes.
        #expect(await h.oauth.ensureFresh(h.provider.kind) == .current)
        #expect(h.transport.requests.count == 1)
    }

    @Test("a response without a refresh token keeps the lineage", arguments: providerNames)
    func keepsLineage(name: String) async throws {
        let h = try Harness(name)
        defer { h.cleanup() }
        h.respond(access: "1", refresh: nil)
        h.clock.advance(4000)
        #expect(await h.oauth.ensureFresh(h.provider.kind) == .refreshed)
        let stored = try #require(h.store.read(h.provider.kind))
        #expect(h.provider.flow.credentialFile.refreshToken(stored) == "refresh-0")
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

    @Test("a transient failure keeps the login in use, backs off, then retries", arguments: providerNames)
    func transient(name: String) async throws {
        let h = try Harness(name)
        defer { h.cleanup() }
        h.transport.enqueue(503, Data("unavailable".utf8))
        h.clock.advance(4000)
        guard case .failed = await h.oauth.ensureFresh(h.provider.kind) else {
            Issue.record("a 503 is transient")
            return
        }
        #expect(h.store.status(h.provider.kind)?.state == .signedIn)
        #expect(await h.oauth.credential(for: h.provider.kind) != nil)
        #expect(h.transport.requests.count == 1)
        h.clock.advance(30)
        guard case .failed = await h.oauth.ensureFresh(h.provider.kind) else {
            Issue.record("inside the back-off no request is made")
            return
        }
        #expect(h.transport.requests.count == 1)
        h.respond(access: "3", refresh: "refresh-3")
        h.clock.advance(31)
        #expect(await h.oauth.ensureFresh(h.provider.kind) == .refreshed)
        #expect(h.transport.requests.count == 2)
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

    @Test("a kind that was never signed in is not refreshed")
    func notSignedIn() async throws {
        let h = try Harness("claude", seeded: false)
        defer { h.cleanup() }
        #expect(await h.oauth.ensureFresh(h.provider.kind) == .notSignedIn)
        #expect(h.transport.requests.isEmpty)
        try h.store.write("not a login", kind: h.provider.kind)
        #expect(await h.oauth.ensureFresh(h.provider.kind) == .notSignedIn)
    }

    @Test("a copy the CLI refreshed in its home is adopted before the daemon spends a refresh token")
    func adoptsTheCLIsCopy() async throws {
        let h = try Harness("codex")
        defer { h.cleanup() }
        // The home is handed out with the stored login in it.
        let home = try #require(await h.oauth.home(for: h.provider.kind))
        let file = home.appendingPathComponent("auth.json")
        #expect(try String(contentsOf: file, encoding: .utf8) == h.store.read(h.provider.kind))
        // The CLI rotates the token inside its home, later than the stored login.
        let rotated = try CredentialFixtures.login(
            h.provider, access: "cli", refresh: "refresh-cli", at: h.clock.now.addingTimeInterval(500))
        try rotated.write(to: file, atomically: true, encoding: .utf8)
        h.clock.advance(4000)
        // Adopted, so the interval restarts from the adoption and nothing is sent.
        #expect(await h.oauth.ensureFresh(h.provider.kind) == .current)
        #expect(h.transport.requests.isEmpty)
        let stored = try #require(h.store.read(h.provider.kind))
        #expect(h.provider.flow.credentialFile.refreshToken(stored) == "refresh-cli")
    }

    @Test("the timer makes the same pass with no run asking")
    func timer() async throws {
        let h = try Harness("claude")
        defer { h.cleanup() }
        h.respond(access: "1", refresh: "refresh-1")
        h.clock.advance(4000)
        await h.oauth.startTimer(interval: 1)
        for _ in 0..<60 where h.transport.requests.isEmpty {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        await h.oauth.stopTimer()
        #expect(h.transport.requests.count == 1)
        let stored = try #require(h.store.read(h.provider.kind))
        #expect(h.provider.flow.credentialFile.refreshToken(stored) == "refresh-1")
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

    @Test("Claude's access token reaches a run in any placement, through the variable its CLI reads")
    func claude() async throws {
        let directory = CredentialFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (port, store) = port(directory)
        let provider = try CredentialFixtures.provider("claude")
        try CredentialFixtures.seed(store, provider, access: "live")
        let expected = ["CLAUDE_CODE_OAUTH_TOKEN": "access-live"]
        #expect(try await port.agentEnvironment(for: .claudeCode, placement: .host) == expected)
        let container = CredentialFixtures.containerPlacement
        #expect(try await port.agentEnvironment(for: .claudeCode, placement: container) == expected)
        #expect(await port.freshAccessToken(.claudeOAuth) == "access-live")
        // The backends that are not Claude get nothing from it, and a refresh token is never served.
        #expect(try await port.agentEnvironment(for: .codexExec, placement: .host).isEmpty)
        #expect(await port.secret(.claudeOAuth) == nil)
        // A stored API key outranks the subscription, as in the CLI.
        try Data("sk-ant-1\n".utf8).write(to: store.credentialURL(.anthropicAPIKey))
        #expect(
            try await port.agentEnvironment(for: .claudeCode, placement: .host)
                == ["ANTHROPIC_API_KEY": "sk-ant-1"])
    }

    @Test("an access token past its expiry is not served")
    func expired() async throws {
        let directory = CredentialFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = ScriptedTransport()
        let (port, store) = port(directory, transport)
        try CredentialFixtures.seed(
            store, try CredentialFixtures.provider("claude"), at: Date(), expiresIn: -60)
        #expect(await port.freshAccessToken(.claudeOAuth) == nil)
        #expect(try await port.agentEnvironment(for: .claudeCode, placement: .host).isEmpty)
    }

    @Test("Codex and Grok get a daemon-kept home holding their login, for a host run")
    func homes() async throws {
        let directory = CredentialFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (port, store) = port(directory)
        for (name, backend, variable, kind) in [
            ("codex", BackendID.codexExec, "CODEX_HOME", CredentialKind.codexAuth),
            ("codex", .codex, "CODEX_HOME", .codexAuth),
            ("grok", .grok, "GROK_HOME", .grokAuth),
        ] {
            try CredentialFixtures.seed(store, try CredentialFixtures.provider(name))
            let env = try await port.agentEnvironment(for: backend, placement: .host)
            let home = try #require(env[variable])
            #expect(env.count == 1)
            #expect(home == store.homeDirectory(kind).path)
            let file = URL(fileURLWithPath: home).appendingPathComponent("auth.json")
            #expect(try String(contentsOf: file, encoding: .utf8) == store.read(kind))
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            #expect(((attributes[.posixPermissions] as? Int) ?? 0) & 0o777 == 0o600)
            // A home on this machine means nothing inside a container.
            #expect(
                try await port.agentEnvironment(
                    for: backend, placement: CredentialFixtures.containerPlacement
                ).isEmpty)
        }
        #expect(await port.secret(.codexAuth) == nil && port.url(for: .codexAuth) != nil)
        #expect(await port.freshAccessToken(.codexAuth) == nil)
        #expect(await port.freshAccessToken(.grokAuth) != nil)
        #expect(await port.subscriptionPlan(.codexAuth) == "pro")
    }

    @Test("a port with no OAuth store still serves static keys and nothing for the logins")
    func staticOnly() async throws {
        let directory = CredentialFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HydrangeadCredentialStore(directory: directory)
        try CredentialFixtures.seed(store, try CredentialFixtures.provider("codex"))
        try Data("sk-1".utf8).write(to: store.credentialURL(.openAIAPIKey))
        let port = HydrangeadCredentialPort(directory: directory)
        #expect(try await port.agentEnvironment(for: .codexExec, placement: .host) == ["OPENAI_API_KEY": "sk-1"])
        try FileManager.default.removeItem(at: store.credentialURL(.openAIAPIKey))
        #expect(try await port.agentEnvironment(for: .codexExec, placement: .host).isEmpty)
        #expect(await port.subscriptionPlan(.codexAuth) == nil)
    }

    @Test("the daemon's runtime host serves the stored login to its backends")
    func daemonWiring() async throws {
        let state = CredentialFixtures.temporaryDirectory("hyd-daemon")
        defer { try? FileManager.default.removeItem(at: state) }
        let configuration = HydrangeadConfiguration(
            stateDirectory: state.path, runtimeDirectory: state.appendingPathComponent("run").path)
        try CredentialFixtures.seed(
            configuration.credentialStore, try CredentialFixtures.provider("claude"), access: "daemon")
        let daemon = HydrangeadDaemon(configuration: configuration)
        let env = try await daemon.runtimeHost.credentials.agentEnvironment(
            for: .claudeCode, placement: .host)
        #expect(env == ["CLAUDE_CODE_OAUTH_TOKEN": "access-daemon"])
    }
}

@Suite struct HydrangeadCredentialReportTests {
    private func configuration() -> (HydrangeadConfiguration, URL) {
        let state = CredentialFixtures.temporaryDirectory("hyd-report")
        return (HydrangeadConfiguration(stateDirectory: state.path), state)
    }

    @Test("--check says which logins are held, which need a new sign-in, and what to run")
    func report() async throws {
        let (configuration, state) = configuration()
        defer { try? FileManager.default.removeItem(at: state) }
        let store = configuration.credentialStore
        let now = Date()
        try CredentialFixtures.seed(
            store, try CredentialFixtures.provider("claude"), access: "SECRET-ACCESS",
            refresh: "SECRET-REFRESH", at: now.addingTimeInterval(-720))
        try CredentialFixtures.seed(store, try CredentialFixtures.provider("codex"), at: now.addingTimeInterval(-60))
        try store.setStatus(
            .init(
                state: .needsLogin, refreshedAt: now.timeIntervalSince1970 - 90_000,
                attemptedAt: now.timeIntervalSince1970 + 5, detail: "the provider rejected the refresh token"),
            kind: .codexAuth)
        try Data("sk-live".utf8).write(to: store.credentialURL(.openAIAPIKey))

        let report = HydrangeadCredentialReport.read(configuration: configuration, now: now)
        let byName = Dictionary(uniqueKeysWithValues: report.logins.map { ($0.name, $0) })
        #expect(byName["claude"]?.summary == "signed in, refreshed 12m ago")
        #expect(byName["grok"]?.summary == "not signed in; run `hydrangead login grok`")
        let codex = try #require(byName["codex"])
        #expect(codex.needsLogin)
        #expect(codex.summary == "NEEDS LOGIN: the provider rejected the refresh token; run `hydrangead login codex`")
        #expect(report.needsLogin)
        #expect(report.keys.first { $0.name == "openai-api-key" }?.summary == "stored")
        #expect(report.keys.first { $0.name == "anthropic-api-key" }?.summary == "not stored")

        let text = await HydrangeadCheckReport.probe(configuration: configuration, path: nil).rendered()
        #expect(text.contains("\ncredentials\n"))
        #expect(text.contains("  login codex: NEEDS LOGIN"))
        #expect(text.contains("  login claude: signed in, refreshed"))
        #expect(!text.contains("SECRET") && !text.contains("sk-live"))
    }

    @Test("a stored file that is not a login, and a login the daemon marked with a failed refresh")
    func variants() throws {
        let (configuration, state) = configuration()
        defer { try? FileManager.default.removeItem(at: state) }
        let store = configuration.credentialStore
        try store.write("garbage", kind: .grokAuth)
        try CredentialFixtures.seed(store, try CredentialFixtures.provider("claude"))
        try store.setStatus(
            .init(state: .signedIn, refreshedAt: Date().timeIntervalSince1970 - 7300, detail: "the last refresh attempt failed"),
            kind: .claudeOAuth)
        let report = HydrangeadCredentialReport.read(configuration: configuration)
        let byName = Dictionary(uniqueKeysWithValues: report.logins.map { ($0.name, $0) })
        #expect(byName["grok"]?.needsLogin == true)
        #expect(byName["claude"]?.summary.contains("refreshed 2h ago; the last refresh attempt failed") == true)
        #expect(byName["claude"]?.needsLogin == false)
    }

    @Test("the control status carries a login that needs a new sign-in as a problem")
    func status() async throws {
        let (configuration, state) = configuration()
        defer { try? FileManager.default.removeItem(at: state) }
        let store = configuration.credentialStore
        try CredentialFixtures.seed(store, try CredentialFixtures.provider("grok"))
        try store.setStatus(
            .init(state: .needsLogin, attemptedAt: Date().timeIntervalSince1970 + 5, detail: "rejected"),
            kind: .grokAuth)
        let daemon = HydrangeadDaemon(configuration: configuration)
        let status = await daemon.controlStatus()
        #expect(status.node.problems.contains { $0.hasPrefix("credentials grok: NEEDS LOGIN") })
    }
}

@Suite struct HydrangeadCredentialConfigurationTests {
    @Test("the credentials knobs default, read from the file, and are refused when wrong")
    func configuration() throws {
        let defaults = try HydrangeadConfigurationTests.decode(#"{"version":1}"#)
        #expect(defaults.credentials == HydrangeadConfiguration.Credentials())
        #expect(defaults.credentials.refreshAfterSeconds == 3600 && defaults.credentials.endpointOverride == nil)
        let configured = try HydrangeadConfigurationTests.decode(
            #"{"version":1,"credentials":{"refreshAfterSeconds":60,"refreshCheckSeconds":5,"endpointOverride":"http://127.0.0.1:9"}}"#)
        #expect(configured.credentials.refreshAfterSeconds == 60)
        #expect(configured.credentials.refreshCheckSeconds == 5)
        #expect(configured.credentials.endpointOverride == "http://127.0.0.1:9")
        for bad in [
            #"{"version":1,"credentials":{"refreshAfterSeconds":0}}"#,
            #"{"version":1,"credentials":{"refreshCheckSeconds":0.5}}"#,
            #"{"version":1,"credentials":{"endpointOverride":"nonsense"}}"#,
        ] {
            #expect(throws: HydrangeadConfigurationError.self) {
                _ = try HydrangeadConfigurationTests.decode(bad)
            }
        }
    }
}
