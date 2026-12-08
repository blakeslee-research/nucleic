import Testing

@testable import HydrangeaVault

@Suite("Public suffix list")
struct PublicSuffixListTests {
    private let list = PublicSuffixList.shared

    @Test("github.io is a public suffix from the private section, so user.github.io is registrable")
    func privateSection() {
        #expect(list.publicSuffix(ofASCIIHost: "user.github.io") == "github.io")
        #expect(list.registrableDomain(ofASCIIHost: "user.github.io") == "user.github.io")
        #expect(list.registrableDomain(ofASCIIHost: "www.user.github.io") == "user.github.io")
        #expect(list.registrableDomain(ofASCIIHost: "github.io") == nil)
        #expect(list.registrableDomain(ofASCIIHost: "other.github.io") != "user.github.io")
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

}
