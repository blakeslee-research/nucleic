import Foundation
import Testing
import HydrangeaTestSupport

@testable import NucleicCore

@Suite("GitHub sign-in (device flow)")
struct GitHubOAuthTests {

    // MARK: - Test doubles

    /// A scripted `Transport`: hands back the next canned body per call and records what was posted,
    /// so the flow is exercised end to end without touching GitHub.
    private final class FakeTransport: @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [String]
        private(set) var requests: [(url: String, body: String)] = []

        init(_ bodies: [String]) { self.bodies = bodies }

        var transport: GitHubOAuth.Transport {
            // `withLock`, not lock()/unlock(): the bare pair is unavailable from an async context.
            { [self] request in
                let body = lock.withLock {
                    requests.append((
                        url: request.url?.absoluteString ?? "",
                        body: String(decoding: request.httpBody ?? Data(), as: UTF8.self)))
                    return bodies.isEmpty ? "{}" : bodies.removeFirst()
                }
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(body.utf8), response)
            }
        }
    }

    /// Records the waits the poll loop asks for (and returns immediately), so backoff is assertable
    /// without any real delay.
    private final class SleepRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var waits: [TimeInterval] = []
        var sleep: @Sendable (TimeInterval) async throws -> Void {
            { [self] seconds in lock.withLock { waits.append(seconds) } }
        }
    }

    private static let deviceCodeBody = """
        {"device_code":"dc-secret","user_code":"WDJB-MJHT",\
        "verification_uri":"https://github.com/login/device","expires_in":899,"interval":5}
        """

    // MARK: - Device-code parsing

    @Test func deviceCodeResponseIsParsed() throws {
        let device = try #require(GitHubOAuth.deviceCode(from: Data(Self.deviceCodeBody.utf8)))
        #expect(device.deviceCode == "dc-secret")
        #expect(device.userCode == "WDJB-MJHT")
        #expect(device.verificationURI == "https://github.com/login/device")
        #expect(device.expiresIn == 899)
        #expect(device.interval == 5)
    }

    /// GitHub returns no `verification_uri_complete`, so Nucleic appends the user code itself — the
    /// difference between the user retyping `WDJB-MJHT` and the page arriving with it filled in.
    @Test func verificationURLCarriesTheUserCode() throws {
        let device = try #require(GitHubOAuth.deviceCode(from: Data(Self.deviceCodeBody.utf8)))
        #expect(
            device.verificationURL?.absoluteString
                == "https://github.com/login/device?user_code=WDJB-MJHT")
    }

    /// A `verification_uri` that already has a query keeps it — the code is appended, not swapped in.
    @Test func verificationURLPreservesAnExistingQuery() throws {
        let body = """
            {"device_code":"dc","user_code":"AAAA-BBBB",\
            "verification_uri":"https://github.example.com/login/device?flow=x"}
            """
        let device = try #require(GitHubOAuth.deviceCode(from: Data(body.utf8)))
        #expect(
            device.verificationURL?.absoluteString
                == "https://github.example.com/login/device?flow=x&user_code=AAAA-BBBB")
    }

    @Test func deviceCodeDefaultsIntervalAndVerificationURI() throws {
        let body = #"{"device_code":"dc","user_code":"AAAA-BBBB"}"#
        let device = try #require(GitHubOAuth.deviceCode(from: Data(body.utf8)))
        // Absent `interval` must not become 0 — that would hammer GitHub straight into a slow_down.
        #expect(device.interval == 5)
        #expect(device.expiresIn == 900)
        #expect(device.verificationURI == "https://github.com/login/device")
    }

    @Test func deviceCodeRejectsResponseWithoutBothCodes() {
        #expect(GitHubOAuth.deviceCode(from: Data(#"{"user_code":"AAAA-BBBB"}"#.utf8)) == nil)
        #expect(GitHubOAuth.deviceCode(from: Data(#"{"device_code":""}"#.utf8)) == nil)
        #expect(GitHubOAuth.deviceCode(from: Data("not json".utf8)) == nil)
    }

    /// An OAuth App without device flow enabled answers the *device-code* request with an error body;
    /// GitHub's own wording is the actionable part, so it must reach the caller intact.
    @Test func deviceCodeRequestSurfacesProviderError() async throws {
        let fake = FakeTransport([
            #"{"error":"device_flow_disabled","error_description":"Device flow is not enabled."}"#
        ])
        let oauth = GitHubOAuth(clientID: "Ov23liTEST", transport: fake.transport, sleep: { _ in })
        await #expect(throws: GitHubOAuth.OAuthError.provider(
            "device_flow_disabled", "Device flow is not enabled.")) {
            try await oauth.requestDeviceCode()
        }
    }

    // MARK: - Poll outcome classification

    @Test func pollOutcomeClassifiesEveryDocumentedReply() {
        #expect(
            GitHubOAuth.pollOutcome(from: Data(#"{"access_token":"gho_abc","scope":"repo"}"#.utf8))
                == .token("gho_abc"))
        #expect(
            GitHubOAuth.pollOutcome(from: Data(#"{"error":"authorization_pending"}"#.utf8)) == .pending)
        #expect(
            GitHubOAuth.pollOutcome(from: Data(#"{"error":"slow_down","interval":10}"#.utf8))
                == .slowDown(10))
        #expect(GitHubOAuth.pollOutcome(from: Data(#"{"error":"slow_down"}"#.utf8)) == .slowDown(nil))
        #expect(
            GitHubOAuth.pollOutcome(from: Data(#"{"error":"access_denied"}"#.utf8)) == .failed(.denied))
        #expect(
            GitHubOAuth.pollOutcome(from: Data(#"{"error":"expired_token"}"#.utf8)) == .failed(.expired))
        #expect(
            GitHubOAuth.pollOutcome(from: Data(#"{"error":"incorrect_device_code","error_description":"bad"}"#.utf8))
                == .failed(.provider("incorrect_device_code", "bad")))
        #expect(GitHubOAuth.pollOutcome(from: Data("<html>".utf8)) == .failed(.malformedResponse))
        // A 200 with neither a token nor an error is not something to keep polling on.
        #expect(GitHubOAuth.pollOutcome(from: Data("{}".utf8)) == .failed(.malformedResponse))
    }

    // MARK: - Full flow

    @Test func signInPollsUntilApprovedAndReturnsTheToken() async throws {
        let fake = FakeTransport([
            Self.deviceCodeBody,
            #"{"error":"authorization_pending"}"#,
            #"{"error":"authorization_pending"}"#,
            #"{"access_token":"gho_granted","token_type":"bearer","scope":"repo,workflow"}"#,
        ])
        let sleeps = SleepRecorder()
        let oauth = GitHubOAuth(
            clientID: "Ov23liTEST", transport: fake.transport, sleep: sleeps.sleep)

        let device = try await oauth.requestDeviceCode()
        let token = try await oauth.pollForToken(device)
        #expect(token == "gho_granted")

        // The device-code request carries the client id and the scopes Managed Git needs.
        #expect(fake.requests[0].url == GitHubOAuth.deviceCodeEndpoint)
        #expect(
            fake.requests[0].body
                == "client_id=Ov23liTEST&scope=repo%20workflow%20read%3Aorg%20read%3Apackages")
        // Every poll re-submits the device code against the token endpoint with the device grant.
        #expect(fake.requests.count == 4)
        for request in fake.requests.dropFirst() {
            #expect(request.url == GitHubOAuth.tokenEndpoint)
            #expect(request.body.contains("device_code=dc-secret"))
            #expect(
                request.body.contains(
                    "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code"))
        }
        // Polling waits GitHub's interval first — never fires the instant the code is shown.
        #expect(sleeps.waits == [5, 5, 5])
    }

    @Test func slowDownBacksOff() async throws {
        let fake = FakeTransport([
            Self.deviceCodeBody,
            #"{"error":"slow_down","interval":12}"#,
            #"{"error":"authorization_pending"}"#,
            #"{"access_token":"gho_granted"}"#,
        ])
        let sleeps = SleepRecorder()
        let oauth = GitHubOAuth(
            clientID: "Ov23liTEST", transport: fake.transport, sleep: sleeps.sleep)
        let device = try await oauth.requestDeviceCode()
        #expect(try await oauth.pollForToken(device) == "gho_granted")
        // The interval GitHub returns wins over the default +5 bump, and it sticks for later polls.
        #expect(sleeps.waits == [5, 12, 12])
    }

    @Test func deniedAndExpiredAreTerminal() async throws {
        for (body, expected) in [
            (#"{"error":"access_denied"}"#, GitHubOAuth.OAuthError.denied),
            (#"{"error":"expired_token"}"#, GitHubOAuth.OAuthError.expired),
        ] {
            let fake = FakeTransport([Self.deviceCodeBody, body])
            let oauth = GitHubOAuth(clientID: "Ov23liTEST", transport: fake.transport, sleep: { _ in })
            let device = try await oauth.requestDeviceCode()
            await #expect(throws: expected) { try await oauth.pollForToken(device) }
            // Terminal means terminal: no further polling after the refusal.
            #expect(fake.requests.count == 2)
        }
    }

    /// The backstop for a GitHub that keeps answering `authorization_pending` past `expires_in`.
    @Test func pollingStopsOnceTheCodeHasExpired() async throws {
        let fake = FakeTransport(
            Array(repeating: #"{"error":"authorization_pending"}"#, count: 50))
        let clock = ClockBox(start: Date(timeIntervalSince1970: 1_000_000))
        let oauth = GitHubOAuth(
            clientID: "Ov23liTEST",
            transport: fake.transport,
            // Each "wait" advances the injected clock instead of the wall clock.
            sleep: { seconds in clock.advance(seconds) },
            now: { clock.value })
        let device = GitHubOAuth.DeviceCode(
            deviceCode: "dc", userCode: "AAAA-BBBB",
            verificationURI: "https://github.com/login/device", expiresIn: 30, interval: 5)

        await #expect(throws: GitHubOAuth.OAuthError.expired) { try await oauth.pollForToken(device) }
        // 30s expiry + one interval of slack, polling every 5s → gives up on the 7th.
        #expect(fake.requests.count == 7)
    }

    /// The user hitting Cancel: the enclosing task is cancelled, so the loop unwinds with nothing
    /// stored. A long real sleep between polls makes this deterministic — whether the cancellation
    /// lands before the loop starts or while it's waiting, the result is the same.
    @Test func cancellationStopsPollingWithoutAToken() async throws {
        let fake = FakeTransport([Self.deviceCodeBody])
        let oauth = GitHubOAuth(
            clientID: "Ov23liTEST", transport: fake.transport,
            sleep: { _ in try await Task.sleep(nanoseconds: 30_000_000_000) })
        let device = try await oauth.requestDeviceCode()
        let task = Task { try await oauth.pollForToken(device) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        // Only the device-code request ever went out; no poll was attempted.
        #expect(fake.requests.count == 1)
    }

    // MARK: - Client-id resolution

    @Test func clientIDPrefersTheUserOverride() {
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: GitHubOAuth.clientIDKey)
        defer {
            if let previous { defaults.set(previous, forKey: GitHubOAuth.clientIDKey) }
            else { defaults.removeObject(forKey: GitHubOAuth.clientIDKey) }
        }

        defaults.set("  Ov23liOVERRIDE  ", forKey: GitHubOAuth.clientIDKey)
        #expect(GitHubOAuth.clientID == "Ov23liOVERRIDE")

        // A blank override falls through to whatever the build baked in — nil when that's empty too,
        // which is what makes the settings UI offer the client-id field instead of a dead button.
        defaults.set("   ", forKey: GitHubOAuth.clientIDKey)
        let builtIn = GitHubOAuth.builtInClientID
        #expect(GitHubOAuth.clientID == (builtIn.isEmpty ? nil : builtIn))
    }

    // MARK: - Encoding

    @Test func formURLEncodeSortsAndEscapes() {
        let encoded = GitHubOAuth.formURLEncode([
            "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
            "client_id": "Ov23li",
        ])
        #expect(
            encoded == "client_id=Ov23li&grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code")
    }
}

/// A hand-cranked clock for the expiry test: the injected `sleep` advances it, `now` reads it.
private final class ClockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    init(start: Date) { date = start }
    var value: Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) {
        lock.withLock { date = date.addingTimeInterval(seconds) }
    }
}
