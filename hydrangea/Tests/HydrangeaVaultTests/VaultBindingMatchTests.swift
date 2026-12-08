import Foundation
import Testing

@testable import HydrangeaVault

@Suite("Vault binding matching")
struct VaultBindingMatchTests {
    private func web(
        _ host: String, scheme: String = "https", port: Int? = nil,
        match: VaultWebBinding.Match = .exactHost, path: String? = nil, allowInsecure: Bool = false
    ) -> VaultWebBinding {
        VaultWebBinding(
            scheme: scheme, host: host, port: port, match: match, path: path,
            allowInsecure: allowInsecure)
    }

    private func origin(
        _ host: String, scheme: String = "https", port: Int? = nil, path: String? = nil
    ) -> VaultOrigin {
        VaultOrigin(scheme: scheme, host: host, port: port, path: path)
    }

    // MARK: Host

    @Test("exactHost requires host equality")
    func exactHost() {
        let binding = web("example.com")
        #expect(VaultOriginMatcher.matches(binding: binding, origin: origin("example.com")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("www.example.com")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("example.org")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("badexample.com")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("example.com.evil.net")))
    }

    @Test("an origin host with userinfo, a port or brackets never matches")
    func malformedOriginHost() {
        let binding = web("example.com")
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("user@example.com")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("example.com:443")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("[::1]")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("example..com")))
    }

    @Test("registrableDomain respects the public suffix list: user.github.io is not other.github.io")
    func registrableDomainPrivateSuffix() {
        let binding = web("user.github.io", match: .registrableDomain)
        #expect(VaultOriginMatcher.matches(binding: binding, origin: origin("www.user.github.io")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("other.github.io")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("github.io")))
    }

    // MARK: Scheme

    @Test("http matches only with allowInsecure, a binding scheme of http and an exact host")
    func httpRules() {
        let insecure = web("localhost", scheme: "http", allowInsecure: true)
        #expect(VaultOriginMatcher.matches(binding: insecure, origin: origin("localhost", scheme: "http")))
        // An https origin does not match an http binding.
        #expect(!VaultOriginMatcher.matches(binding: insecure, origin: origin("localhost", scheme: "https")))
        // allowInsecure is required.
        let noFlag = web("localhost", scheme: "http", allowInsecure: false)
        #expect(!VaultOriginMatcher.matches(binding: noFlag, origin: origin("localhost", scheme: "http")))
        // A binding that says https and also sets allowInsecure still refuses http.
        let httpsFlag = web("localhost", scheme: "https", allowInsecure: true)
        #expect(!VaultOriginMatcher.matches(binding: httpsFlag, origin: origin("localhost", scheme: "http")))
        // http is never matched by registrable domain.
        let byDomain = web("www.example.com", scheme: "http", match: .registrableDomain, allowInsecure: true)
        #expect(!VaultOriginMatcher.matches(binding: byDomain, origin: origin("www.example.com", scheme: "http")))
        #expect(!VaultOriginMatcher.matches(binding: byDomain, origin: origin("app.example.com", scheme: "http")))
    }

    // MARK: Port

    // MARK: Path

    @Test("a binding path is a segment prefix")
    func segmentPrefix() {
        let binding = web("example.com", path: "/app")
        #expect(VaultOriginMatcher.matches(binding: binding, origin: origin("example.com", path: "/app")))
        #expect(VaultOriginMatcher.matches(binding: binding, origin: origin("example.com", path: "/app/")))
        #expect(VaultOriginMatcher.matches(binding: binding, origin: origin("example.com", path: "/app/x")))
        #expect(VaultOriginMatcher.matches(binding: binding, origin: origin("example.com", path: "/app/x/y")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("example.com", path: "/application")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("example.com", path: "/app2")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("example.com", path: "/ap")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("example.com", path: "/other/app")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("example.com", path: "/")))
        // Paths are case sensitive.
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("example.com", path: "/App")))
    }

    @Test("paths that could hide a different path never match a path-bound binding")
    func hiddenPaths() {
        let binding = web("example.com", path: "/app")
        for path in [
            "/app/../admin", "/app/./x", "/app/..", "/app/%2e%2e/admin", "/app/%2E/x",
            "/app%2Fx", "/app\\x", "/app?x=1", "/app#frag", "/app/x\n", "app/x", "",
        ] {
            #expect(
                !VaultOriginMatcher.matches(binding: binding, origin: origin("example.com", path: path)),
                "path of length \(path.utf8.count) matched")
        }
        // The same paths do not matter to a binding without a path.
        #expect(VaultOriginMatcher.matches(binding: web("example.com"), origin: origin("example.com", path: "/a/../b")))
    }

    // MARK: matchesAny, matchesTop

    // MARK: Validation

    // MARK: Codable

    private func encode(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private func decode(_ json: String) throws -> VaultBinding {
        try JSONDecoder().decode(VaultBinding.self, from: Data(json.utf8))
    }

}
