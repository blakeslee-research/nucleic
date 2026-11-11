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

    private func validationError(_ binding: VaultWebBinding) -> VaultBindingValidationError? {
        do throws(VaultBindingValidationError) {
            try binding.validate()
            return nil
        } catch {
            return error
        }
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

    @Test("the default match is exactHost")
    func defaultIsExact() {
        #expect(VaultWebBinding(host: "example.com").match == .exactHost)
        #expect(VaultWebBinding(host: "example.com").scheme == "https")
        #expect(!VaultWebBinding(host: "example.com").allowInsecure)
    }

    @Test("the origin host is lowercased before comparing")
    func originHostLowercased() {
        let binding = web("example.com")
        #expect(VaultOriginMatcher.matches(binding: binding, origin: origin("EXAMPLE.com")))
        #expect(VaultOriginMatcher.matches(binding: binding, origin: origin("Example.COM")))
    }

    @Test("one trailing dot is stripped from the origin host, and only one")
    func trailingDot() {
        let binding = web("example.com")
        #expect(VaultOriginMatcher.matches(binding: binding, origin: origin("example.com.")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("example.com..")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin(".")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("")))
        // A trailing dot on the stored binding host is invalid and never matches.
        #expect(!VaultOriginMatcher.matches(binding: web("example.com."), origin: origin("example.com")))
    }

    @Test("a non-ASCII origin host never matches")
    func nonASCIIHost() {
        #expect(!VaultOriginMatcher.matches(binding: web("xn--bcher-kva.example"), origin: origin("bücher.example")))
        #expect(!VaultOriginMatcher.matches(binding: web("example.com"), origin: origin("exämple.com")))
        // The Kelvin sign lowercases to an ASCII k; it must not fold into one.
        #expect(!VaultOriginMatcher.matches(binding: web("kfc.com"), origin: origin("\u{212A}fc.com")))
        // The A-label form is what matches.
        #expect(VaultOriginMatcher.matches(binding: web("xn--bcher-kva.example"), origin: origin("xn--bcher-kva.example")))
    }

    @Test("an origin host with userinfo, a port or brackets never matches")
    func malformedOriginHost() {
        let binding = web("example.com")
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("user@example.com")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("example.com:443")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("[::1]")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("example..com")))
    }

    @Test("registrableDomain matches subdomains of the same registrable domain")
    func registrableDomain() {
        let binding = web("www.example.com", match: .registrableDomain)
        #expect(VaultOriginMatcher.matches(binding: binding, origin: origin("example.com")))
        #expect(VaultOriginMatcher.matches(binding: binding, origin: origin("accounts.example.com")))
        #expect(VaultOriginMatcher.matches(binding: binding, origin: origin("a.b.example.com")))
        #expect(VaultOriginMatcher.matches(binding: binding, origin: origin("WWW.Example.com.")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("example.org")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("notexample.com")))
        let multi = web("shop.bbc.co.uk", match: .registrableDomain)
        #expect(VaultOriginMatcher.matches(binding: multi, origin: origin("news.bbc.co.uk")))
        #expect(!VaultOriginMatcher.matches(binding: multi, origin: origin("itv.co.uk")))
    }

    @Test("registrableDomain respects the public suffix list: user.github.io is not other.github.io")
    func registrableDomainPrivateSuffix() {
        let binding = web("user.github.io", match: .registrableDomain)
        #expect(VaultOriginMatcher.matches(binding: binding, origin: origin("www.user.github.io")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("other.github.io")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("github.io")))
    }

    @Test("registrableDomain refuses when either side is a bare public suffix")
    func registrableDomainBareSuffix() {
        // Origin is a bare suffix.
        #expect(!VaultOriginMatcher.matches(binding: web("example.com", match: .registrableDomain), origin: origin("com")))
        // Binding is a bare suffix, even when the origin equals it.
        #expect(!VaultOriginMatcher.matches(binding: web("github.io", match: .registrableDomain), origin: origin("github.io")))
        #expect(!VaultOriginMatcher.matches(binding: web("github.io", match: .registrableDomain), origin: origin("user.github.io")))
        #expect(!VaultOriginMatcher.matches(binding: web("co.uk", match: .registrableDomain), origin: origin("bbc.co.uk")))
        // The same bare suffix still matches exactly.
        #expect(VaultOriginMatcher.matches(binding: web("github.io"), origin: origin("github.io")))
    }

    @Test("registrableDomain never matches an IP literal, exact host still can")
    func registrableDomainIPLiteral() {
        let byDomain = web("127.0.0.1", match: .registrableDomain)
        #expect(!VaultOriginMatcher.matches(binding: byDomain, origin: origin("127.0.0.1")))
        #expect(!VaultOriginMatcher.matches(binding: web("example.com", match: .registrableDomain), origin: origin("1.2.3.4")))
        #expect(VaultOriginMatcher.matches(binding: web("127.0.0.1"), origin: origin("127.0.0.1")))
        #expect(!VaultOriginMatcher.matches(binding: web("127.0.0.1"), origin: origin("127.0.0.2")))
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

    @Test("an unknown or differently cased scheme never matches")
    func otherSchemes() {
        #expect(!VaultOriginMatcher.matches(binding: web("example.com", scheme: "ftp"), origin: origin("example.com", scheme: "ftp")))
        #expect(!VaultOriginMatcher.matches(binding: web("example.com"), origin: origin("example.com", scheme: "HTTPS")))
        #expect(!VaultOriginMatcher.matches(binding: web("example.com"), origin: origin("example.com", scheme: "")))
        #expect(!VaultOriginMatcher.matches(binding: web("example.com"), origin: origin("example.com", scheme: "javascript")))
    }

    // MARK: Port

    @Test("ports compare after applying the scheme default")
    func ports() {
        #expect(VaultOriginMatcher.matches(binding: web("example.com"), origin: origin("example.com", port: 443)))
        #expect(VaultOriginMatcher.matches(binding: web("example.com", port: 443), origin: origin("example.com")))
        #expect(VaultOriginMatcher.matches(binding: web("example.com", port: 443), origin: origin("example.com", port: 443)))
        #expect(!VaultOriginMatcher.matches(binding: web("example.com"), origin: origin("example.com", port: 8443)))
        #expect(!VaultOriginMatcher.matches(binding: web("example.com", port: 8443), origin: origin("example.com")))
        #expect(VaultOriginMatcher.matches(binding: web("example.com", port: 8443), origin: origin("example.com", port: 8443)))
        // The http default is 80, not 443.
        let insecure = web("lab.test", scheme: "http", allowInsecure: true)
        #expect(VaultOriginMatcher.matches(binding: insecure, origin: origin("lab.test", scheme: "http", port: 80)))
        #expect(!VaultOriginMatcher.matches(binding: insecure, origin: origin("lab.test", scheme: "http", port: 443)))
        let insecure80 = web("lab.test", scheme: "http", port: 80, allowInsecure: true)
        #expect(VaultOriginMatcher.matches(binding: insecure80, origin: origin("lab.test", scheme: "http")))
    }

    @Test("an out-of-range port never matches")
    func badPorts() {
        #expect(!VaultOriginMatcher.matches(binding: web("example.com", port: 0), origin: origin("example.com", port: 0)))
        #expect(!VaultOriginMatcher.matches(binding: web("example.com", port: 70000), origin: origin("example.com", port: 70000)))
        #expect(!VaultOriginMatcher.matches(binding: web("example.com", port: -1), origin: origin("example.com", port: -1)))
    }

    // MARK: Path

    @Test("no binding path matches any origin path, or none")
    func nilPath() {
        let binding = web("example.com")
        #expect(VaultOriginMatcher.matches(binding: binding, origin: origin("example.com")))
        #expect(VaultOriginMatcher.matches(binding: binding, origin: origin("example.com", path: "/")))
        #expect(VaultOriginMatcher.matches(binding: binding, origin: origin("example.com", path: "/any/where")))
    }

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

    @Test("a binding path with a trailing slash matches only below it")
    func trailingSlashPath() {
        let binding = web("example.com", path: "/app/")
        #expect(VaultOriginMatcher.matches(binding: binding, origin: origin("example.com", path: "/app/")))
        #expect(VaultOriginMatcher.matches(binding: binding, origin: origin("example.com", path: "/app/x")))
        #expect(!VaultOriginMatcher.matches(binding: binding, origin: origin("example.com", path: "/app")))
        let root = web("example.com", path: "/")
        #expect(VaultOriginMatcher.matches(binding: root, origin: origin("example.com", path: "/")))
        #expect(VaultOriginMatcher.matches(binding: root, origin: origin("example.com", path: "/x")))
    }

    @Test("an origin with no path does not match a binding that has one")
    func missingOriginPath() {
        #expect(!VaultOriginMatcher.matches(binding: web("example.com", path: "/app"), origin: origin("example.com")))
        #expect(!VaultOriginMatcher.matches(binding: web("example.com", path: "/"), origin: origin("example.com")))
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

    @Test("a binding path that does not start with a slash never matches")
    func badBindingPath() {
        #expect(!VaultOriginMatcher.matches(binding: web("example.com", path: "app"), origin: origin("example.com", path: "/app")))
        #expect(!VaultOriginMatcher.matches(binding: web("example.com", path: ""), origin: origin("example.com", path: "/app")))
    }

    // MARK: matchesAny, matchesTop

    @Test("matchesAny finds a web binding and ignores app bindings")
    func matchesAny() {
        let bindings: [VaultBinding] = [
            .appMacOS(bundleID: "com.example.app", teamID: nil),
            .appLinux(executable: "/usr/bin/example", atspiName: nil),
            .web(web("other.example.org")),
            .web(web("example.com", path: "/login")),
        ]
        #expect(VaultOriginMatcher.matchesAny(bindings: bindings, origin: origin("example.com", path: "/login/step")))
        #expect(VaultOriginMatcher.matchesAny(bindings: bindings, origin: origin("other.example.org")))
        #expect(!VaultOriginMatcher.matchesAny(bindings: bindings, origin: origin("example.com", path: "/home")))
        #expect(!VaultOriginMatcher.matchesAny(bindings: [], origin: origin("example.com")))
        #expect(!VaultOriginMatcher.matchesAny(bindings: Array(bindings.prefix(2)), origin: origin("example.com")))
    }

    @Test("ssoOrigins match the top-level page by exact host and port, https only")
    func ssoOrigins() {
        let sso = ["accounts.example.com", "https://login.example.net", "https://idp.example.org:8443"]
        #expect(VaultOriginMatcher.matchesTop(ssoOrigins: sso, topOrigin: origin("accounts.example.com")))
        #expect(VaultOriginMatcher.matchesTop(ssoOrigins: sso, topOrigin: origin("ACCOUNTS.example.com.")))
        #expect(VaultOriginMatcher.matchesTop(ssoOrigins: sso, topOrigin: origin("login.example.net", port: 443)))
        #expect(VaultOriginMatcher.matchesTop(ssoOrigins: sso, topOrigin: origin("idp.example.org", port: 8443)))
        // The path of the top origin is not considered.
        #expect(VaultOriginMatcher.matchesTop(ssoOrigins: sso, topOrigin: origin("accounts.example.com", path: "/signin")))
        // Not a registrable-domain match, not another port, not another host.
        #expect(!VaultOriginMatcher.matchesTop(ssoOrigins: sso, topOrigin: origin("www.example.com")))
        #expect(!VaultOriginMatcher.matchesTop(ssoOrigins: sso, topOrigin: origin("idp.example.org")))
        #expect(!VaultOriginMatcher.matchesTop(ssoOrigins: sso, topOrigin: origin("accounts.example.com", port: 8443)))
        // https only, on both sides.
        #expect(!VaultOriginMatcher.matchesTop(ssoOrigins: sso, topOrigin: origin("accounts.example.com", scheme: "http", port: 443)))
        #expect(!VaultOriginMatcher.matchesTop(ssoOrigins: ["http://accounts.example.com"], topOrigin: origin("accounts.example.com")))
        // A non-ASCII top host never matches, and an empty list matches nothing.
        #expect(!VaultOriginMatcher.matchesTop(ssoOrigins: sso, topOrigin: origin("accóunts.example.com")))
        #expect(!VaultOriginMatcher.matchesTop(ssoOrigins: [], topOrigin: origin("accounts.example.com")))
    }

    @Test("malformed ssoOrigins entries are skipped and never match")
    func malformedSSOOrigins() {
        let entries = [
            "", "https://", "https://user@accounts.example.com", "https://accounts.example.com/path",
            "https://accounts.example.com?x=1", "accounts.example.com:0", "accounts.example.com:99999",
            "accounts.example.com:abc", "https://accounts.example.com:443:80", "bücher.example",
            "ftp://accounts.example.com", "https://[::1]",
        ]
        for entry in entries {
            #expect(
                !VaultOriginMatcher.matchesTop(ssoOrigins: [entry], topOrigin: origin("accounts.example.com")),
                "entry of length \(entry.utf8.count) matched")
        }
        // One bad entry does not hide a good one.
        #expect(VaultOriginMatcher.matchesTop(ssoOrigins: ["", "accounts.example.com"], topOrigin: origin("accounts.example.com")))
    }

    // MARK: Validation

    @Test("a well-formed binding validates")
    func validBindings() throws {
        try web("example.com").validate()
        try web("www.example.com", port: 8443, match: .registrableDomain, path: "/login").validate()
        try web("localhost", scheme: "http", allowInsecure: true).validate()
        try web("127.0.0.1", scheme: "http", port: 8080, allowInsecure: true).validate()
        try web("xn--bcher-kva.example").validate()
    }

    @Test("validation refuses a bad host, naming the field and a length, never the value")
    func invalidHosts() {
        let sentinel = "VAULT-SENTINEL-HOST"
        let cases: [(String, VaultBindingValidationError.Reason)] = [
            ("", .empty),
            ("Example.com", .notLowercase),
            ("example.com.", .trailingDot),
            ("example..com", .emptyLabel),
            (".example.com", .emptyLabel),
            ("user@example.com", .containsUserinfo),
            ("bücher.example", .notASCII),
            ("exa mple.com", .invalidCharacter),
            ("example.com:443", .invalidCharacter),
            ("[::1]", .invalidCharacter),
            ("example.com/path", .invalidCharacter),
            (String(repeating: "a", count: 64) + ".com", .labelTooLong),
            (String(repeating: "a.", count: 130) + "com", .tooLong),
        ]
        for (host, reason) in cases {
            guard let error = validationError(web(host)) else {
                Issue.record("host of length \(host.utf8.count) validated")
                continue
            }
            #expect(error.field == .host)
            #expect(error.reason == reason, "host of length \(host.utf8.count)")
            #expect(host.isEmpty || !error.description.contains(host))
        }
        let userinfo = validationError(web(sentinel.lowercased() + "@x.com"))
        #expect(userinfo != nil)
        #expect(userinfo?.description.contains("sentinel") == false)
        #expect(userinfo?.description.contains("host") == true)
    }

    @Test("validation refuses http without allowInsecure, unknown schemes, bad ports and bad paths")
    func invalidOtherFields() {
        func reason(_ binding: VaultWebBinding) -> (VaultBindingValidationError.Field, VaultBindingValidationError.Reason)? {
            guard let error = validationError(binding) else { return nil }
            return (error.field, error.reason)
        }
        #expect(reason(web("example.com", scheme: "http"))?.1 == .insecureSchemeNotAllowed)
        #expect(reason(web("example.com", scheme: "http"))?.0 == .scheme)
        #expect(reason(web("example.com", scheme: "ftp"))?.1 == .unsupportedScheme)
        #expect(reason(web("example.com", scheme: "HTTPS"))?.1 == .unsupportedScheme)
        #expect(reason(web("example.com", port: 0))?.0 == .port)
        #expect(reason(web("example.com", port: 65536))?.1 == .outOfRange)
        #expect(reason(web("example.com", port: -5))?.1 == .outOfRange)
        #expect(reason(web("example.com", path: "app"))?.1 == .mustStartWithSlash)
        #expect(reason(web("example.com", path: ""))?.1 == .mustStartWithSlash)
        #expect(reason(web("example.com", path: "/a?b"))?.1 == .invalidCharacter)
        #expect(reason(web("example.com", path: "/a#b"))?.1 == .invalidCharacter)
        #expect(reason(web("example.com", path: "/" + String(repeating: "a", count: 3000)))?.1 == .tooLong)
    }

    @Test("validation refuses a binding that could never match by domain")
    func unmatchableBindings() {
        func reason(_ binding: VaultWebBinding) -> VaultBindingValidationError.Reason? {
            validationError(binding)?.reason
        }
        #expect(reason(web("com", match: .registrableDomain)) == .noRegistrableDomain)
        #expect(reason(web("github.io", match: .registrableDomain)) == .noRegistrableDomain)
        #expect(reason(web("127.0.0.1", match: .registrableDomain)) == .noRegistrableDomain)
        #expect(reason(web("www.example.com", scheme: "http", match: .registrableDomain, allowInsecure: true)) == .registrableDomainNeedsHTTPS)
        #expect(reason(web("com")) == nil)
    }

    // MARK: Codable

    private func encode(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private func decode(_ json: String) throws -> VaultBinding {
        try JSONDecoder().decode(VaultBinding.self, from: Data(json.utf8))
    }

    @Test("a web binding round-trips and optional keys are absent when nil or false")
    func webRoundTrip() throws {
        let minimal = VaultBinding.web(web("example.com"))
        let minimalJSON = try encode(minimal)
        #expect(minimalJSON == #"{"host":"example.com","match":"exactHost","scheme":"https","type":"web"}"#)
        #expect(try decode(minimalJSON) == minimal)

        let full = VaultBinding.web(
            web("insecure.example", scheme: "http", port: 8080, match: .exactHost, path: "/lab", allowInsecure: true))
        let fullJSON = try encode(full)
        #expect(
            fullJSON
                == #"{"allowInsecure":true,"host":"insecure.example","match":"exactHost","path":"/lab","port":8080,"scheme":"http","type":"web"}"#)
        #expect(try decode(fullJSON) == full)

        let domain = VaultBinding.web(web("example.com", match: .registrableDomain))
        let domainJSON = try encode(domain)
        #expect(domainJSON.contains(#""match":"registrableDomain""#))
        #expect(!domainJSON.contains("port"))
        #expect(!domainJSON.contains("path"))
        #expect(!domainJSON.contains("allowInsecure"))
        #expect(try decode(domainJSON) == domain)
    }

    @Test("an explicit allowInsecure false decodes, and a missing match reads as exactHost")
    func lenientDecoding() throws {
        let explicit = try decode(#"{"type":"web","scheme":"https","host":"a.example","match":"exactHost","allowInsecure":false}"#)
        #expect(explicit == .web(web("a.example")))
        let noMatch = try decode(#"{"type":"web","scheme":"https","host":"a.example"}"#)
        #expect(noMatch == .web(web("a.example", match: .exactHost)))
    }

    @Test("a macOS app binding round-trips with teamID absent when nil")
    func macOSRoundTrip() throws {
        let noTeam = VaultBinding.appMacOS(bundleID: "com.example.app", teamID: nil)
        let noTeamJSON = try encode(noTeam)
        #expect(noTeamJSON == #"{"bundleID":"com.example.app","platform":"macOS","type":"app"}"#)
        #expect(try decode(noTeamJSON) == noTeam)

        let withTeam = VaultBinding.appMacOS(bundleID: "com.example.app", teamID: "ABCDE12345")
        let withTeamJSON = try encode(withTeam)
        #expect(withTeamJSON == #"{"bundleID":"com.example.app","platform":"macOS","teamID":"ABCDE12345","type":"app"}"#)
        #expect(try decode(withTeamJSON) == withTeam)
    }

    @Test("a Linux app binding round-trips with atspiName absent when nil")
    func linuxRoundTrip() throws {
        let plain = VaultBinding.appLinux(executable: "/usr/bin/example", atspiName: nil)
        let plainJSON = try encode(plain)
        #expect(plainJSON == #"{"executable":"/usr/bin/example","platform":"linux","type":"app"}"#)
        #expect(try decode(plainJSON) == plain)

        let named = VaultBinding.appLinux(executable: "/usr/bin/example", atspiName: "Example")
        let namedJSON = try encode(named)
        #expect(namedJSON == #"{"atspiName":"Example","executable":"/usr/bin/example","platform":"linux","type":"app"}"#)
        #expect(try decode(namedJSON) == named)
    }

    @Test("encoding is deterministic")
    func deterministicEncoding() throws {
        let binding = VaultBinding.web(web("example.com", port: 8443, match: .registrableDomain, path: "/x"))
        let first = try encode([binding, binding])
        for _ in 0..<5 {
            #expect(try encode([binding, binding]) == first)
        }
    }

    @Test("an unknown type or platform is refused with an error that names the field only")
    func unknownTypeRefused() {
        let sentinel = "VAULT-SENTINEL-KIND"
        func failure(_ json: String) -> String? {
            do {
                _ = try decode(json)
                return nil
            } catch {
                return String(describing: error)
            }
        }
        let type = failure(#"{"type":"\#(sentinel)","scheme":"https","host":"example.com"}"#)
        #expect(type != nil)
        #expect(type?.contains("type") == true)
        #expect(type?.contains(sentinel) == false)

        let platform = failure(#"{"type":"app","platform":"\#(sentinel)","bundleID":"x"}"#)
        #expect(platform != nil)
        #expect(platform?.contains("platform") == true)
        #expect(platform?.contains(sentinel) == false)

        let match = failure(#"{"type":"web","scheme":"https","host":"example.com","match":"\#(sentinel)"}"#)
        #expect(match != nil)
        #expect(match?.contains("match") == true)
        #expect(match?.contains(sentinel) == false)

        // Missing type, wrong case, and missing required fields are all refused.
        #expect(failure(#"{"scheme":"https","host":"example.com"}"#) != nil)
        #expect(failure(#"{"type":"Web","scheme":"https","host":"example.com"}"#) != nil)
        #expect(failure(#"{"type":"app","platform":"MacOS","bundleID":"x"}"#) != nil)
        #expect(failure(#"{"type":"app","platform":"macOS"}"#) != nil)
        #expect(failure(#"{"type":"web","scheme":"https"}"#) != nil)
    }
}
