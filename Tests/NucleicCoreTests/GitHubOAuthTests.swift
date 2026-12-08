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

    /// GitHub returns no `verification_uri_complete`, so Nucleic appends the user code itself — the
    /// difference between the user retyping `WDJB-MJHT` and the page arriving with it filled in.
    @Test func verificationURLCarriesTheUserCode() throws {
        let device = try #require(GitHubOAuth.deviceCode(from: Data(Self.deviceCodeBody.utf8)))
        #expect(
            device.verificationURL?.absoluteString
                == "https://github.com/login/device?user_code=WDJB-MJHT")
    }

    @Test func deviceCodeRejectsResponseWithoutBothCodes() {
        #expect(GitHubOAuth.deviceCode(from: Data(#"{"user_code":"AAAA-BBBB"}"#.utf8)) == nil)
        #expect(GitHubOAuth.deviceCode(from: Data(#"{"device_code":""}"#.utf8)) == nil)
        #expect(GitHubOAuth.deviceCode(from: Data("not json".utf8)) == nil)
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

}

