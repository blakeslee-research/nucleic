import Testing

@testable import HydrangeaVault

@Suite("Public suffix list")
struct PublicSuffixListTests {
    private let list = PublicSuffixList.shared

    @Test("the bundled snapshot parses with both sections")
    func snapshotLoads() {
        #expect(list.icannRuleCount > 1000)
        #expect(list.privateRuleCount > 100)
    }

    @Test("an ordinary suffix: example.com is registrable under com")
    func ordinarySuffix() {
        #expect(list.publicSuffix(ofASCIIHost: "www.example.com") == "com")
        #expect(list.registrableDomain(ofASCIIHost: "example.com") == "example.com")
        #expect(list.registrableDomain(ofASCIIHost: "a.b.www.example.com") == "example.com")
    }

    @Test("github.io is a public suffix from the private section, so user.github.io is registrable")
    func privateSection() {
        #expect(list.publicSuffix(ofASCIIHost: "user.github.io") == "github.io")
        #expect(list.registrableDomain(ofASCIIHost: "user.github.io") == "user.github.io")
        #expect(list.registrableDomain(ofASCIIHost: "www.user.github.io") == "user.github.io")
        #expect(list.registrableDomain(ofASCIIHost: "github.io") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "other.github.io") != "user.github.io")
    }

    @Test("co.uk is a two-label suffix")
    func multiLabelSuffix() {
        #expect(list.registrableDomain(ofASCIIHost: "bbc.co.uk") == "bbc.co.uk")
        #expect(list.registrableDomain(ofASCIIHost: "www.bbc.co.uk") == "bbc.co.uk")
        #expect(list.registrableDomain(ofASCIIHost: "co.uk") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "uk") == nil)
    }

    @Test("a wildcard rule makes every label under it a suffix")
    func wildcardRule() {
        // The list has `*.ck`: `foo.ck` is a public suffix.
        #expect(list.publicSuffix(ofASCIIHost: "foo.ck") == "foo.ck")
        #expect(list.registrableDomain(ofASCIIHost: "foo.ck") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "bar.foo.ck") == "bar.foo.ck")
        #expect(list.registrableDomain(ofASCIIHost: "baz.bar.foo.ck") == "bar.foo.ck")
        // The wildcard does not make the parent itself a rule: `ck` alone is a bare suffix.
        #expect(list.registrableDomain(ofASCIIHost: "ck") == nil)
    }

    @Test("an exception rule overrides its wildcard")
    func exceptionRule() {
        // The list has `!www.ck`: `www.ck` is registrable even though `*.ck` is a rule.
        #expect(list.publicSuffix(ofASCIIHost: "www.ck") == "ck")
        #expect(list.registrableDomain(ofASCIIHost: "www.ck") == "www.ck")
        #expect(list.registrableDomain(ofASCIIHost: "sub.www.ck") == "www.ck")
    }

    @Test("wildcard and exception rules from custom text, with a longer exception chain")
    func customRules() {
        let custom = PublicSuffixList(
            rules: """
                // ===BEGIN ICANN DOMAINS===
                *.kobe.jp
                !city.kobe.jp
                jp
                // ===END ICANN DOMAINS===
                // ===BEGIN PRIVATE DOMAINS===
                example.dev
                // ===END PRIVATE DOMAINS===
                """)
        #expect(custom.icannRuleCount == 3)
        #expect(custom.privateRuleCount == 1)
        #expect(custom.registrableDomain(ofASCIIHost: "a.kobe.jp") == nil)
        #expect(custom.registrableDomain(ofASCIIHost: "x.a.kobe.jp") == "x.a.kobe.jp")
        #expect(custom.registrableDomain(ofASCIIHost: "city.kobe.jp") == "city.kobe.jp")
        #expect(custom.registrableDomain(ofASCIIHost: "www.city.kobe.jp") == "city.kobe.jp")
        #expect(custom.registrableDomain(ofASCIIHost: "me.example.dev") == "me.example.dev")
        #expect(custom.registrableDomain(ofASCIIHost: "example.dev") == nil)
    }

    @Test("the implicit rule * applies when nothing matches")
    func fallbackRule() {
        let custom = PublicSuffixList(rules: "com\n")
        // No rule for `zz`: the last label is the suffix.
        #expect(custom.publicSuffix(ofASCIIHost: "host.example.zz") == "zz")
        #expect(custom.registrableDomain(ofASCIIHost: "host.example.zz") == "example.zz")
        #expect(custom.registrableDomain(ofASCIIHost: "example.zz") == "example.zz")
        #expect(custom.registrableDomain(ofASCIIHost: "zz") == nil)
        // A single-label host is a bare suffix too.
        #expect(custom.registrableDomain(ofASCIIHost: "localhost") == nil)
        #expect(
            PublicSuffixList.shared.registrableDomain(ofASCIIHost: "box.example.nosuchtld")
                == "example.nosuchtld")
    }

    @Test("IP literals have no registrable domain")
    func ipLiterals() {
        #expect(list.registrableDomain(ofASCIIHost: "127.0.0.1") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "192.168.1.20") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "10.0.0") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "0x7f.0x1") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "[::1]") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "[2001:db8::1]") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "2001:db8::1") == nil)
        #expect(list.publicSuffix(ofASCIIHost: "127.0.0.1") == nil)
    }

    @Test("a bare public suffix has no registrable domain")
    func bareSuffix() {
        #expect(list.registrableDomain(ofASCIIHost: "com") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "github.io") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "co.uk") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "foo.ck") == nil)
        #expect(list.publicSuffix(ofASCIIHost: "co.uk") == "co.uk")
    }

    @Test("A-label hosts work: an internationalized rule is stored as punycode")
    func aLabels() {
        // `рф` is stored as xn--p1ai.
        #expect(list.publicSuffix(ofASCIIHost: "xn--80ak6aa92e.xn--p1ai") == "xn--p1ai")
        #expect(
            list.registrableDomain(ofASCIIHost: "www.xn--80ak6aa92e.xn--p1ai")
                == "xn--80ak6aa92e.xn--p1ai")
        #expect(list.registrableDomain(ofASCIIHost: "xn--p1ai") == nil)
    }

    @Test("the caller must normalize: uppercase, trailing dot and non-ASCII hosts are malformed")
    func callerNormalizes() {
        #expect(list.registrableDomain(ofASCIIHost: "example.com") == "example.com")
        #expect(list.registrableDomain(ofASCIIHost: "Example.com") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "EXAMPLE.COM") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "example.com.") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "bücher.example.com") == nil)
        // Lowercasing the Kelvin sign would give an ASCII k; it must stay refused.
        #expect(list.registrableDomain(ofASCIIHost: "\u{212A}.example.com") == nil)
    }

    @Test("empty and malformed hosts have no registrable domain")
    func malformedHosts() {
        #expect(list.registrableDomain(ofASCIIHost: "") == nil)
        #expect(list.registrableDomain(ofASCIIHost: ".") == nil)
        #expect(list.registrableDomain(ofASCIIHost: ".example.com") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "example..com") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "exa mple.com") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "user@example.com") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "example.com:443") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "example.com/path") == nil)
        #expect(
            list.registrableDomain(ofASCIIHost: String(repeating: "a", count: 64) + ".example.com")
                == nil)
    }

    @Test("a malformed rule is skipped, never half-applied")
    func malformedRules() {
        let custom = PublicSuffixList(
            rules: """
                Upper.case
                a..b
                bücher.example
                foo.*.bar
                ok.example
                """)
        #expect(custom.icannRuleCount == 1)
        #expect(custom.registrableDomain(ofASCIIHost: "x.ok.example") == "x.ok.example")
    }
}
