import Foundation
import HydrangeaCore
import HydrangeaPluginClaude
import Testing

@testable import NucleicCore

/// A rejected refresh token (`invalid_grant`) is latched against its credential generation: the
/// provider credential sweep used to repeat the request, and the error line, every 60 s for hours.
/// The broker runs here over a scripted token endpoint and an in-memory login store, so no real
/// Keychain item is read or written.
@Suite("Claude broker invalid_grant latch", .serialized, .isolatedContainerSettings)
struct ClaudeCredentialBrokerInvalidGrantTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date
        init(_ date: Date) { self.date = date }
        var now: Date { lock.withLock { date } }
        func advance(_ seconds: TimeInterval) { lock.withLock { date = date.addingTimeInterval(seconds) } }
    }

    private final class MemoryStore: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        init(_ value: String?) { self.value = value }
        func read() -> String? { lock.withLock { value } }
        func write(_ json: String) -> Bool { lock.withLock { value = json; return true } }
        var loginStore: ClaudeCredentialBroker.LoginStore {
            .init(read: { self.read() }, write: { self.write($0) })
        }
    }

    /// Answers each token-endpoint request with the next scripted status and body, counting them.
    private final class Endpoint: @unchecked Sendable {
        struct Reply {
            let status: Int
            let body: Data
        }
        private let lock = NSLock()
        private var replies: [Reply]
        private(set) var requests = 0
        init(_ replies: [Reply]) { self.replies = replies }
        var calls: Int { lock.withLock { requests } }
        func next() -> Reply {
            lock.withLock {
                requests += 1
                return replies.count > 1 ? replies.removeFirst() : replies[0]
            }
        }
        var oauth: (Clock) -> ClaudeOAuth {
            { clock in
                ClaudeOAuth(transport: { request in
                    let reply = self.next()
                    let response = HTTPURLResponse(
                        url: request.url!, statusCode: reply.status, httpVersion: nil,
                        headerFields: nil)!
                    return (reply.body, response)
                }, now: { clock.now })
            }
        }
    }

    private static let rejection = Endpoint.Reply(
        status: 400,
        body: Data(#"{"error":"invalid_grant","error_description":"Refresh token not found or invalid"}"#.utf8))

    private static func tokenReply(access: String, refresh: String) -> Endpoint.Reply {
        let object: [String: Any] = [
            "access_token": access, "refresh_token": refresh, "expires_in": 8 * 3600,
            "scope": "user:profile user:inference",
        ]
        return .init(status: 200, body: try! JSONSerialization.data(withJSONObject: object))
    }

    private static func login(
        access: String, refresh: String, expiresIn seconds: TimeInterval
    ) -> String {
        let expiresAt = Int((start.timeIntervalSince1970 + seconds) * 1_000)
        return """
            {"claudeAiOauth":{"accessToken":"\(access)","refreshToken":"\(refresh)",\
            "expiresAt":\(expiresAt),"scopes":["user:profile","user:inference"]}}
            """
    }

    /// A broker whose stored login expires in ten minutes — inside the 30-minute refresh leeway.
    private func makeBroker(
        endpoint: Endpoint, store: MemoryStore, clock: Clock
    ) -> ClaudeCredentialBroker {
        ClaudeCredentialBroker(
            containerManager: nil, oauth: endpoint.oauth(clock), now: { clock.now },
            loginStore: store.loginStore)
    }

    private func nearExpiryStore(refresh: String = "refresh-1") -> MemoryStore {
        MemoryStore(Self.login(access: "access-1", refresh: refresh, expiresIn: 600))
    }

    private func makeSpec() throws -> (ContainerSpec, home: String) {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("broker-invalid-grant-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let spec = ContainerSpec(
            name: "broker-invalid-grant", image: "test", mounts: [], workdir: home,
            env: ["CLAUDE_CONFIG_DIR": home], idleTimeout: 60, agentHomeStaging: home,
            agentHomeWritable: home)
        return (spec, home)
    }

    // MARK: Latch

    @Test func anInvalidGrantLatchesTheGenerationAndRecordsNeedsLogin() async {
        let clock = Clock(Self.start)
        let endpoint = Endpoint([Self.rejection])
        let broker = makeBroker(endpoint: endpoint, store: nearExpiryStore(), clock: clock)

        #expect(await broker.needsLoginStatus() == nil)
        let token = await broker.freshAccessToken()

        #expect(token == "access-1")  // unexpired, so still served
        #expect(endpoint.calls == 1)
        let status = await broker.needsLoginStatus()
        #expect(status?.generation == ClaudeCredentialBroker.generation(of: "refresh-1"))
        #expect(status?.since == Self.start)
        #expect(status?.detail.contains("invalid_grant") == true)
        #expect(await broker.latchLogCount == 1)
    }

    @Test func aSecondCallInTheSameGenerationMakesNoNetworkCallAndLogsNothing() async {
        let clock = Clock(Self.start)
        let endpoint = Endpoint([Self.rejection])
        let broker = makeBroker(endpoint: endpoint, store: nearExpiryStore(), clock: clock)
        _ = await broker.freshAccessToken()

        for _ in 0..<5 {
            clock.advance(60)  // one provider-credential sweep apart
            #expect(await broker.refreshLatchActive())
            #expect(await broker.freshAccessToken() == "access-1")
        }

        #expect(endpoint.calls == 1)
        #expect(await broker.latchLogCount == 1)
        #expect(await broker.needsLoginStatus()?.since == Self.start)  // not re-recorded
    }

    @Test func needsLoginIsReportedOnceTheAccessTokenExpires() async {
        let clock = Clock(Self.start)
        let endpoint = Endpoint([Self.rejection])
        let broker = makeBroker(endpoint: endpoint, store: nearExpiryStore(), clock: clock)
        _ = await broker.freshAccessToken()

        clock.advance(11 * 60)  // past the stored expiry
        #expect(await broker.freshAccessToken() == nil)
        #expect(await broker.needsLoginStatus() != nil)
        #expect(endpoint.calls == 1)
        #expect(await broker.latchLogCount == 1)
    }

    @Test func theLatchNeverLogsOrRecordsTheTokenItself() async throws {
        let clock = Clock(Self.start)
        let broker = makeBroker(
            endpoint: Endpoint([Self.rejection]), store: nearExpiryStore(refresh: "super-secret-rt"),
            clock: clock)
        _ = await broker.freshAccessToken()

        let status = try #require(await broker.needsLoginStatus())
        #expect(!status.generation.contains("super-secret-rt"))
        #expect(status.generation.count == 12)
        #expect(ClaudeCredentialBroker.generation(of: "refresh-1")
            != ClaudeCredentialBroker.generation(of: "refresh-2"))
    }

    // MARK: Clearing

    @Test func aNewerCredentialClearsTheLatchAndRefreshesAgain() async {
        let clock = Clock(Self.start)
        let endpoint = Endpoint([Self.rejection, Self.tokenReply(access: "access-3", refresh: "refresh-3")])
        let store = nearExpiryStore()
        let broker = makeBroker(endpoint: endpoint, store: store, clock: clock)
        _ = await broker.freshAccessToken()
        #expect(await broker.refreshLatchActive())

        // The elected refresher's rotation arrives over the mesh: a different refresh token.
        _ = store.write(Self.login(access: "access-2", refresh: "refresh-2", expiresIn: 300))
        #expect(await broker.refreshLatchActive() == false)
        #expect(await broker.needsLoginStatus() == nil)

        // Near expiry again, so the new generation is refreshed (one request, a fresh endpoint reply).
        #expect(await broker.freshAccessToken() == "access-3")
        #expect(endpoint.calls == 2)
        #expect(await broker.needsLoginStatus() == nil)
    }

    @Test func aNewerGenerationThatIsRejectedAgainLatchesAndLogsAgain() async {
        let clock = Clock(Self.start)
        let endpoint = Endpoint([Self.rejection])
        let store = nearExpiryStore()
        let broker = makeBroker(endpoint: endpoint, store: store, clock: clock)
        _ = await broker.freshAccessToken()

        _ = store.write(Self.login(access: "access-2", refresh: "refresh-2", expiresIn: 300))
        _ = await broker.freshAccessToken()

        #expect(endpoint.calls == 2)
        #expect(await broker.latchLogCount == 2)
        #expect(await broker.needsLoginStatus()?.generation
            == ClaudeCredentialBroker.generation(of: "refresh-2"))
    }

    @Test func aSuccessfulLoginClearsTheLatch() async {
        let clock = Clock(Self.start)
        let store = nearExpiryStore()
        let broker = ClaudeCredentialBroker(
            containerManager: nil, oauth: Self.rejectingRefreshAcceptingExchange(clock: clock),
            now: { clock.now }, loginStore: store.loginStore)
        _ = await broker.freshAccessToken()
        #expect(await broker.needsLoginStatus() != nil)

        let result = await broker.loginRemotely(boundLoopbackPort: nil) { _ in
            RemoteLoginCode(code: "pasted-code")
        }

        #expect(result == .connected)
        #expect(await broker.needsLoginStatus() == nil)
        #expect(store.read()?.contains("login-access") == true)
    }

    /// One OAuth client whose refresh requests are rejected and whose code exchange succeeds.
    private static func rejectingRefreshAcceptingExchange(clock: Clock) -> ClaudeOAuth {
        ClaudeOAuth(transport: { request in
            let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
            let reply = body.contains("authorization_code")
                ? tokenReply(access: "login-access", refresh: "login-rt") : rejection
            let response = HTTPURLResponse(
                url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: nil)!
            return (reply.body, response)
        }, now: { clock.now })
    }

    // MARK: Per-turn preparation

    @Test func prepareStopsRefreshingTheLatchedGenerationAndReportsNeedsLoginAtExpiry() async throws {
        let clock = Clock(Self.start)
        let endpoint = Endpoint([Self.rejection])
        let broker = makeBroker(endpoint: endpoint, store: nearExpiryStore(), clock: clock)
        let (spec, home) = try makeSpec()
        defer { try? FileManager.default.removeItem(atPath: home) }

        // The first turn hits the endpoint once, latches, and still has a usable access token.
        #expect(await broker.prepare(container: spec) == .ready(accessToken: "access-1"))
        #expect(endpoint.calls == 1)
        #expect(await broker.latchLogCount == 1)

        // Later turns and sweeps in the same generation make no request and log nothing.
        #expect(await broker.prepare(container: spec) == .ready(accessToken: "access-1"))
        #expect(await broker.freshAccessToken() == "access-1")
        #expect(endpoint.calls == 1)
        #expect(await broker.latchLogCount == 1)

        clock.advance(11 * 60)
        guard case .loginRequired(let message) = await broker.prepare(container: spec) else {
            Issue.record("expected loginRequired once the access token expired")
            return
        }
        #expect(message.contains("sign in again"))
        #expect(endpoint.calls == 1)
    }

    @Test func prepareAndTheSweepShareOneLatch() async throws {
        let clock = Clock(Self.start)
        let endpoint = Endpoint([Self.rejection])
        let broker = makeBroker(endpoint: endpoint, store: nearExpiryStore(), clock: clock)
        let (spec, home) = try makeSpec()
        defer { try? FileManager.default.removeItem(atPath: home) }

        _ = await broker.freshAccessToken()  // the sweep latches it first
        #expect(await broker.prepare(container: spec) == .ready(accessToken: "access-1"))
        #expect(endpoint.calls == 1)
        #expect(await broker.latchLogCount == 1)
    }

    // MARK: Published needs-login status

    private final class Nudges: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func bump() { lock.withLock { value += 1 } }
    }

    private final class LoginStates: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String?] = []
        var all: [String?] { lock.withLock { values } }
        func record(_ message: String?) { lock.withLock { values.append(message) } }
    }

    @Test func theObserverIsNudgedWhenTheLatchIsSetAndWhenANewerGenerationReleasesIt() async {
        let clock = Clock(Self.start)
        let store = nearExpiryStore()
        let broker = makeBroker(endpoint: Endpoint([Self.rejection]), store: store, clock: clock)
        let nudges = Nudges()
        await broker.setLoginNeedObserver { nudges.bump() }

        _ = await broker.freshAccessToken()
        #expect(nudges.count == 1)  // latched

        _ = await broker.freshAccessToken()
        #expect(nudges.count == 1)  // same generation: nothing new to publish

        _ = store.write(Self.login(access: "access-2", refresh: "refresh-2", expiresIn: 12 * 3600))
        #expect(await broker.refreshLatchActive() == false)
        #expect(nudges.count == 2)  // released by the newer generation
    }

    @Test func aLatchedCredentialIsLoginNeededOnlyOnceItsAccessTokenHasExpired() async throws {
        let clock = Clock(Self.start)
        let store = nearExpiryStore()
        let broker = makeBroker(endpoint: Endpoint([Self.rejection]), store: store, clock: clock)
        _ = await broker.freshAccessToken()

        // Latched, but the unexpired access token still serves: nobody is asked to sign in yet.
        #expect(await broker.needsLoginStatus() != nil)
        #expect(await broker.loginRequiredStatus() == nil)
        #expect(await broker.loginNeededMessage() == nil)

        clock.advance(11 * 60)
        let message = try #require(await broker.loginNeededMessage())
        #expect(message.contains("invalid_grant"))
        #expect(message.contains("sign in again"))
        #expect(await broker.loginRequiredStatus()?.generation
            == ClaudeCredentialBroker.generation(of: "refresh-1"))

        // A newer generation mirrored in clears it without a sign-in.
        _ = store.write(Self.login(access: "access-2", refresh: "refresh-2", expiresIn: 12 * 3600))
        #expect(await broker.loginNeededMessage() == nil)
    }

    @Test func aLatchedCredentialNeedsASealUntilANewerGenerationLands() async {
        let clock = Clock(Self.start)
        let store = nearExpiryStore()
        let broker = makeBroker(endpoint: Endpoint([Self.rejection]), store: store, clock: clock)
        #expect(await broker.refreshLatchActive() == false)  // the predicate behind claudeCredentialNeedsSeal

        _ = await broker.freshAccessToken()
        #expect(await broker.refreshLatchActive())

        // The same copy sealed again is the same generation: still needs a seal.
        _ = store.write(Self.login(access: "access-1b", refresh: "refresh-1", expiresIn: 600))
        #expect(await broker.refreshLatchActive())

        _ = store.write(Self.login(access: "access-2", refresh: "refresh-2", expiresIn: 12 * 3600))
        #expect(await broker.refreshLatchActive() == false)
    }

    @Test func thePortReportsNeedsLoginForALatchedExpiredCredentialAndClearsOnANewOne() async throws {
        let clock = Clock(Self.start)
        let store = nearExpiryStore()
        let broker = makeBroker(endpoint: Endpoint([Self.rejection]), store: store, clock: clock)
        let (spec, home) = try makeSpec()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let port = NucleicCredentialPort(sources: .init(claude: broker, codexPlan: { nil }))
        let nudges = Nudges()
        await broker.setLoginNeedObserver { nudges.bump() }

        _ = await broker.freshAccessToken()  // latched while the access token still serves
        clock.advance(11 * 60)  // and now it has expired too

        let outcome = await port.claudeEnvironmentOutcome(placement: .container(spec))
        guard case .loginRequired(let message) = outcome else {
            Issue.record("expected an explicit needs-login outcome, got \(outcome)")
            return
        }
        #expect(message.contains("sign in again"))
        #expect(outcome.environment.isEmpty)
        // The environment API keeps its shape: empty, so the CLI emits its own diagnostic.
        let env = try await port.agentEnvironment(
            for: .claudeCode, placement: .container(spec), model: nil)
        #expect(env["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
        #expect(await broker.loginNeededMessage() != nil)
        #expect(nudges.count >= 1)

        // A newer generation lands: the next start is ready and the reported state is cleared.
        _ = store.write(Self.login(access: "access-2", refresh: "refresh-2", expiresIn: 12 * 3600))
        let ready = await port.claudeEnvironmentOutcome(placement: .container(spec))
        #expect(ready == .environment(["CLAUDE_CODE_OAUTH_TOKEN": "access-2"]))
        #expect(await broker.loginNeededMessage() == nil)
    }

    @Test func thePortHandsEachPreparationsLoginStateToItsSink() async throws {
        let (spec, home) = try makeSpec()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let states = LoginStates()
        func port(_ preparation: ClaudeCredentialBroker.Preparation) -> NucleicCredentialPort {
            NucleicCredentialPort(sources: .init(
                prepareClaudeContainer: { _ in preparation },
                claudeLoginState: { states.record($0) }, codexPlan: { nil }))
        }

        _ = await port(.loginRequired("sign in")).claudeEnvironmentOutcome(placement: .container(spec))
        _ = await port(.ready(accessToken: "t")).claudeEnvironmentOutcome(placement: .container(spec))
        _ = await port(.refreshed(accessToken: "t2")).claudeEnvironmentOutcome(placement: .container(spec))
        _ = await port(.unavailable("no home")).claudeEnvironmentOutcome(placement: .container(spec))

        #expect(states.all == ["sign in", nil, nil])  // unavailable says nothing either way
    }

    // MARK: Reports bound to a credential generation

    @Test func aReportFromAnOlderGenerationIsClearedWhenANewerGenerationLands() async {
        let clock = Clock(Self.start)
        let store = nearExpiryStore()
        let broker = makeBroker(endpoint: Endpoint([Self.rejection]), store: store, clock: clock)
        let nudges = Nudges()
        await broker.setLoginNeedObserver { nudges.bump() }

        await broker.noteLoginState("Claude could not refresh the login — sign in again")
        #expect(await broker.loginNeededMessage() != nil)
        #expect(nudges.count == 1)
        // The same generation seen again does not drop it.
        _ = store.write(Self.login(access: "access-1b", refresh: "refresh-1", expiresIn: 600))
        #expect(await broker.loginNeededMessage() != nil)

        // A usable replacement from the mesh: asking for the message alone drops the old report.
        _ = store.write(Self.login(access: "access-2", refresh: "refresh-2", expiresIn: 12 * 3600))
        #expect(await broker.loginNeededMessage() == nil)
        #expect(nudges.count == 2)
    }

    @Test func aReportFromAnOlderGenerationIsClearedWhenARefreshSucceeds() async {
        let clock = Clock(Self.start)
        let endpoint = Endpoint([Self.tokenReply(access: "access-2", refresh: "refresh-1")])
        let store = nearExpiryStore()
        let broker = makeBroker(endpoint: endpoint, store: store, clock: clock)

        await broker.noteLoginState("Claude could not refresh the login — sign in again")
        #expect(await broker.loginNeededMessage() != nil)

        // The refresh keeps the refresh token (same generation) yet mints a usable access token.
        #expect(await broker.freshAccessToken() == "access-2")
        #expect(endpoint.calls == 1)
        #expect(await broker.loginNeededMessage() == nil)
    }

    @Test func aReportFromAnOlderGenerationIsClearedWhenAPreparationSeesTheReplacement() async throws {
        let clock = Clock(Self.start)
        let store = nearExpiryStore()
        let broker = makeBroker(endpoint: Endpoint([Self.rejection]), store: store, clock: clock)
        let (spec, home) = try makeSpec()
        defer { try? FileManager.default.removeItem(atPath: home) }

        await broker.noteLoginState("sign in")
        _ = store.write(Self.login(access: "access-2", refresh: "refresh-2", expiresIn: 12 * 3600))
        #expect(await broker.prepare(container: spec) == .ready(accessToken: "access-2"))
        #expect(await broker.loginNeededMessage() == nil)
    }

    // MARK: Host placement

    private func hostPort(_ broker: ClaudeCredentialBroker, apiKey: String? = nil) -> NucleicCredentialPort {
        NucleicCredentialPort(sources: .init(
            claudeAccessToken: { await broker.freshAccessToken() },
            claudeLoginState: { await broker.noteLoginState($0) },
            claudeLatchedLoginMessage: { await broker.latchedLoginMessage() },
            codexPlan: { nil }, hostAnthropicAPIKey: { apiKey }))
    }

    @Test func hostPlacementReportsNeedsLoginForALatchedExpiredCredential() async throws {
        let clock = Clock(Self.start)
        let store = nearExpiryStore()
        let broker = makeBroker(endpoint: Endpoint([Self.rejection]), store: store, clock: clock)
        let port = hostPort(broker)

        _ = await broker.freshAccessToken()  // latched while the access token still serves
        // Still unexpired: the host run takes the token, nobody is asked to sign in.
        #expect(await port.claudeEnvironmentOutcome(placement: .host)
            == .environment(["CLAUDE_CODE_OAUTH_TOKEN": "access-1"]))

        clock.advance(11 * 60)
        let outcome = await port.claudeEnvironmentOutcome(placement: .host)
        guard case .loginRequired(let message) = outcome else {
            Issue.record("expected host placement to report needs-login, got \(outcome)")
            return
        }
        #expect(message.contains("invalid_grant"))
        #expect(outcome.environment.isEmpty)
        #expect(await broker.loginNeededMessage() == message)
        // The environment API keeps its shape: empty, so the CLI emits its own diagnostic.
        let env = try await port.agentEnvironment(for: .claudeCode, placement: .host, model: nil)
        #expect(env["CLAUDE_CODE_OAUTH_TOKEN"] == nil)

        // A newer generation lands: the host run is ready and nothing is left published.
        _ = store.write(Self.login(access: "access-2", refresh: "refresh-2", expiresIn: 12 * 3600))
        #expect(await port.claudeEnvironmentOutcome(placement: .host)
            == .environment(["CLAUDE_CODE_OAUTH_TOKEN": "access-2"]))
        #expect(await broker.loginNeededMessage() == nil)
    }

    @Test func hostPlacementKeepsAPlainEnvironmentWhenNoLatchIsTheCause() async {
        let clock = Clock(Self.start)
        // No stored login at all: the CLI may use its own, so the environment stays empty.
        let empty = makeBroker(endpoint: Endpoint([Self.rejection]), store: MemoryStore(nil), clock: clock)
        #expect(await hostPort(empty).claudeEnvironmentOutcome(placement: .host) == .environment([:]))
        #expect(await empty.loginNeededMessage() == nil)

        // A latched credential with an API key set: the key outranks the login, no sign-in asked.
        let store = nearExpiryStore()
        let latched = makeBroker(endpoint: Endpoint([Self.rejection]), store: store, clock: clock)
        _ = await latched.freshAccessToken()
        clock.advance(11 * 60)
        #expect(await hostPort(latched, apiKey: "sk-ant-test").claudeEnvironmentOutcome(placement: .host)
            == .environment([:]))
    }

    @Test func aReplacementLandingBeforeThePortReportsIsNotStampedWithTheOldFailure() async throws {
        let clock = Clock(Self.start)
        let store = nearExpiryStore()
        let broker = makeBroker(endpoint: Endpoint([Self.rejection]), store: store, clock: clock)
        let (spec, home) = try makeSpec()
        defer { try? FileManager.default.removeItem(atPath: home) }
        _ = await broker.freshAccessToken()  // latch generation 1
        clock.advance(11 * 60)

        // The preparation fails for generation 1; before the port reports it, a replacement lands
        // and its callback clears the broker's state.
        let evaluated = await broker.prepareEvaluated(container: spec)
        guard case .loginRequired(let message) = evaluated.preparation else {
            Issue.record("expected loginRequired, got \(evaluated.preparation)")
            return
        }
        _ = store.write(Self.login(access: "access-2", refresh: "refresh-2", expiresIn: 12 * 3600))
        await broker.noteLoginState(nil)

        await broker.noteLoginState(message, evaluatedGeneration: evaluated.generation)
        #expect(await broker.loginNeededMessage() == nil)
        // Still nothing once the healthy replacement is asked about again.
        #expect(await broker.prepare(container: spec) == .ready(accessToken: "access-2"))
        #expect(await broker.loginNeededMessage() == nil)

        // The same wiring through the port: the replacement lands inside the preparation window.
        let store2 = nearExpiryStore()
        let broker2 = makeBroker(endpoint: Endpoint([Self.rejection]), store: store2, clock: clock)
        _ = await broker2.freshAccessToken()
        clock.advance(11 * 60)
        let sources = NucleicCredentialPort.Sources(
            prepareClaudeContainer: { _ in .unavailable("unused") },
            claudeLoginState: { await broker2.noteLoginState($0) },
            codexPlan: { nil })
        var racing = sources
        racing.prepareClaudeContainerEvaluated = { spec in
            let result = await broker2.prepareEvaluated(container: spec)
            _ = store2.write(Self.login(access: "access-3", refresh: "refresh-3", expiresIn: 12 * 3600))
            await broker2.noteLoginState(nil)
            return result
        }
        racing.claudeLoginStateEvaluated = { message, generation in
            await broker2.noteLoginState(message, evaluatedGeneration: generation)
        }
        let outcome = await NucleicCredentialPort(sources: racing)
            .claudeEnvironmentOutcome(placement: .container(spec))
        guard case .loginRequired = outcome else {
            Issue.record("expected the stale preparation to report loginRequired, got \(outcome)")
            return
        }
        #expect(await broker2.loginNeededMessage() == nil)
    }

    // MARK: Host reporting and clears carry the evaluated generation

    /// A broker-backed port as the app wires it, with an optional hook that runs after host
    /// placement obtained the latched message and before it reports it.
    private func evaluatedHostPort(
        _ broker: ClaudeCredentialBroker, afterLatched: @escaping @Sendable () async -> Void = {}
    ) -> NucleicCredentialPort {
        var sources = NucleicCredentialPort.Sources(
            claudeAccessToken: { await broker.freshAccessToken() },
            claudeLoginState: { await broker.noteLoginState($0) },
            claudeLatchedLoginMessage: { await broker.latchedLoginMessage() },
            codexPlan: { nil }, hostAnthropicAPIKey: { nil })
        sources.claudeLatchedLoginEvaluated = {
            let latched = await broker.latchedLoginMessageEvaluated()
            await afterLatched()
            return latched
        }
        sources.claudeLoginStateEvaluated = { message, generation in
            await broker.noteLoginState(message, evaluatedGeneration: generation)
        }
        return NucleicCredentialPort(sources: sources)
    }

    @Test func hostPlacementWithAReplacementBetweenLatchedMessageAndReportLeavesNoMessage() async {
        let clock = Clock(Self.start)
        let store = nearExpiryStore()
        let broker = makeBroker(endpoint: Endpoint([Self.rejection]), store: store, clock: clock)
        _ = await broker.freshAccessToken()  // latch generation 1
        clock.advance(11 * 60)

        // Generation 2 lands, and its callback clears the broker's state, after host placement
        // obtained generation 1's message and before it reports it.
        let port = evaluatedHostPort(broker) {
            _ = store.write(Self.login(access: "access-2", refresh: "refresh-2", expiresIn: 12 * 3600))
            await broker.noteLoginState(nil)
        }
        let outcome = await port.claudeEnvironmentOutcome(placement: .host)
        guard case .loginRequired(let message) = outcome else {
            Issue.record("expected the stale host read to report loginRequired, got \(outcome)")
            return
        }
        #expect(message.contains("invalid_grant"))

        // The old failure was not bound to generation 2, and later checks have nothing to keep.
        #expect(await broker.loginNeededMessage() == nil)
        #expect(await broker.latchedLoginMessage() == nil)
        #expect(await port.claudeEnvironmentOutcome(placement: .host)
            == .environment(["CLAUDE_CODE_OAUTH_TOKEN": "access-2"]))
        #expect(await broker.loginNeededMessage() == nil)
    }

    @Test func hostPlacementReportsTheLatchedMessageAgainstItsGeneration() async {
        let clock = Clock(Self.start)
        let store = nearExpiryStore()
        let broker = makeBroker(endpoint: Endpoint([Self.rejection]), store: store, clock: clock)
        _ = await broker.freshAccessToken()
        clock.advance(11 * 60)

        let latched = await broker.latchedLoginMessageEvaluated()
        #expect(latched?.generation.value == ClaudeCredentialBroker.generation(of: "refresh-1"))
        let outcome = await evaluatedHostPort(broker).claudeEnvironmentOutcome(placement: .host)
        #expect(outcome == .loginRequired(latched?.message ?? ""))
        #expect(await broker.loginNeededMessage() == latched?.message)
    }

    @Test func aReadyForAnOlderGenerationDoesNotClearANewerReport() async {
        let clock = Clock(Self.start)
        let store = nearExpiryStore()
        let broker = makeBroker(endpoint: Endpoint([Self.rejection]), store: store, clock: clock)
        let older = ClaudeCredentialBroker.EvaluatedGeneration(
            ClaudeCredentialBroker.generation(of: "refresh-1"))
        let newer = ClaudeCredentialBroker.EvaluatedGeneration(
            ClaudeCredentialBroker.generation(of: "refresh-2"))

        // Generation 2 is stored and reported failed; a slow preparation of generation 1 then
        // finishes ready.
        _ = store.write(Self.login(access: "access-2", refresh: "refresh-2", expiresIn: 600))
        await broker.noteLoginState("sign in", evaluatedGeneration: newer)
        await broker.noteLoginState(nil, evaluatedGeneration: older)
        #expect(await broker.loginNeededMessage() == "sign in")

        // A clear for the report's own generation does clear it.
        await broker.noteLoginState(nil, evaluatedGeneration: newer)
        #expect(await broker.loginNeededMessage() == nil)
    }

    @Test func aReadyPreparationThroughThePortClearsOnlyItsOwnGenerationsReport() async throws {
        let clock = Clock(Self.start)
        let store = nearExpiryStore()
        let broker = makeBroker(endpoint: Endpoint([Self.rejection]), store: store, clock: clock)
        let (spec, home) = try makeSpec()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let older = ClaudeCredentialBroker.EvaluatedGeneration(
            ClaudeCredentialBroker.generation(of: "refresh-1"))

        var sources = NucleicCredentialPort.Sources(
            prepareClaudeContainer: { _ in .unavailable("unused") },
            claudeLoginState: { await broker.noteLoginState($0) }, codexPlan: { nil })
        sources.claudeLoginStateEvaluated = { message, generation in
            await broker.noteLoginState(message, evaluatedGeneration: generation)
        }
        // Generation 1's preparation finishes ready after generation 2 was stored and reported.
        sources.prepareClaudeContainerEvaluated = { _ in
            _ = store.write(Self.login(access: "access-2", refresh: "refresh-2", expiresIn: 600))
            await broker.noteLoginState("sign in")
            return .init(preparation: .ready(accessToken: "access-1"), generation: older)
        }
        let port = NucleicCredentialPort(sources: sources)
        #expect(await port.claudeEnvironmentOutcome(placement: .container(spec))
            == .environment(["CLAUDE_CODE_OAUTH_TOKEN": "access-1"]))
        #expect(await broker.loginNeededMessage() == "sign in")

        // A ready for the stored generation clears it.
        sources.prepareClaudeContainerEvaluated = { _ in
            .init(
                preparation: .refreshed(accessToken: "access-2"),
                generation: .init(ClaudeCredentialBroker.generation(of: "refresh-2")))
        }
        _ = await NucleicCredentialPort(sources: sources)
            .claudeEnvironmentOutcome(placement: .container(spec))
        #expect(await broker.loginNeededMessage() == nil)
    }

    @Test func aRefreshedPreparationReportsTheGenerationOfTheCredentialItReturned() async throws {
        let clock = Clock(Self.start)
        let endpoint = Endpoint([Self.tokenReply(access: "access-2", refresh: "refresh-2")])
        let store = nearExpiryStore()
        let broker = makeBroker(endpoint: endpoint, store: store, clock: clock)
        let (spec, home) = try makeSpec()
        defer { try? FileManager.default.removeItem(atPath: home) }

        let evaluated = await broker.prepareEvaluated(container: spec)
        #expect(evaluated.preparation == .refreshed(accessToken: "access-2"))
        #expect(evaluated.generation.value == ClaudeCredentialBroker.generation(of: "refresh-2"))
    }

    @Test func anAPIKeyTurnThroughThePortLeavesANewerSubscriptionReportInPlace() async throws {
        let clock = Clock(Self.start)
        let store = nearExpiryStore(refresh: "refresh-2")
        let broker = makeBroker(endpoint: Endpoint([Self.rejection]), store: store, clock: clock)
        let (spec, home) = try makeSpec()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let newer = ClaudeCredentialBroker.EvaluatedGeneration(
            ClaudeCredentialBroker.generation(of: "refresh-2"))
        await broker.noteLoginState("sign in", evaluatedGeneration: newer)
        #expect(await broker.loginNeededMessage() == "sign in")

        // An ANTHROPIC_API_KEY turn is `.ready(nil)` with no evaluated generation: it says
        // nothing about the subscription login, so the report stays.
        var sources = NucleicCredentialPort.Sources(
            prepareClaudeContainer: { _ in .unavailable("unused") },
            claudeLoginState: { await broker.noteLoginState($0) }, codexPlan: { nil })
        sources.claudeLoginStateEvaluated = { message, generation in
            await broker.noteLoginState(message, evaluatedGeneration: generation)
        }
        sources.prepareClaudeContainerEvaluated = { _ in
            .init(preparation: .ready(accessToken: nil), generation: .init(nil))
        }
        #expect(await NucleicCredentialPort(sources: sources)
            .claudeEnvironmentOutcome(placement: .container(spec)) == .environment([:]))
        #expect(await broker.loginNeededMessage() == "sign in")

        // Same through the legacy (non-evaluated) source.
        let legacy = NucleicCredentialPort.Sources(
            prepareClaudeContainer: { _ in .ready(accessToken: nil) },
            claudeLoginState: { await broker.noteLoginState($0) }, codexPlan: { nil })
        #expect(await NucleicCredentialPort(sources: legacy)
            .claudeEnvironmentOutcome(placement: .container(spec)) == .environment([:]))
        #expect(await broker.loginNeededMessage() == "sign in")
    }

    @Test func aMirrorLandingDuringAFailedRefreshIsReportedForTheGenerationThatLanded() async throws {
        let clock = Clock(Self.start)
        let store = nearExpiryStore()
        let (spec, home) = try makeSpec()
        defer { try? FileManager.default.removeItem(atPath: home) }
        // The refresh fails transiently, and while it is in flight another mesh member mirrors a
        // newer generation whose access token has already expired.
        let oauth = ClaudeOAuth(transport: { request in
            _ = store.write(Self.login(access: "access-2", refresh: "refresh-2", expiresIn: -60))
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (Data(), response)
        }, now: { clock.now })
        let broker = ClaudeCredentialBroker(
            containerManager: nil, oauth: oauth, now: { clock.now }, loginStore: store.loginStore)

        let evaluated = await broker.prepareEvaluated(container: spec)
        guard case .loginRequired(let message) = evaluated.preparation else {
            Issue.record("expected loginRequired, got \(evaluated.preparation)")
            return
        }
        // The outcome was decided from the credential that landed, so that is its generation.
        let landed = ClaudeCredentialBroker.generation(of: "refresh-2")
        #expect(evaluated.generation.value == landed)

        await broker.noteLoginState(message, evaluatedGeneration: evaluated.generation)
        #expect(await broker.loginNeededMessage() == message)
    }
}
