import Foundation
import Testing

@testable import NucleicCore

/// The app's loopback redirect listener (macOS). Split from `ClaudeOAuthTests` when the OAuth flows
/// moved into the plugins (A2 P10): the listener stays host-side.
struct OAuthLoopbackTests {
    // MARK: - Loopback callback parsing (macOS)

    #if canImport(Network)
    @Test func loopbackParsesCodeAndState() throws {
        let request = "GET /callback?code=abc123&state=xyz HTTP/1.1\r\nHost: localhost\r\n\r\n"
        let callback = try #require(OAuthLoopback.parseCallback(fromRequestLine: request))
        #expect(callback.code == "abc123")
        #expect(callback.state == "xyz")
    }

    @Test func loopbackIgnoresRequestsMissingParams() {
        #expect(OAuthLoopback.parseCallback(
            fromRequestLine: "GET /favicon.ico HTTP/1.1") == nil)
        #expect(OAuthLoopback.parseCallback(
            fromRequestLine: "GET /callback?code=only HTTP/1.1") == nil)
    }
    #endif
}
