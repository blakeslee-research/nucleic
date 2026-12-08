import Foundation
import Testing

@testable import HydrangeaProtocol

// h3-sdk-fix-7 (item 6, H3-D157): a project's clone URL goes to the user's other devices, so a token or a password inside
// a remote URL must never leave this device. `TransferGitProbe.normalizedRemote` (HydrangeaCore) and
// `ProjectDescriptor.publishableCloneURL` (here) decide "may this `<scheme>://` URL be taken apart, and where do the
// userinfo and the query end" by ONE byte rule, `HydrangeaRemoteURLBytes`; each keeps its own output form. These tests
// check the OUTPUT (no byte of a secret appears), never how Foundation's `URL` or `URLComponents` parse a password that
// holds `/` (that differs between Darwin and Linux). Every secret below is a made-up placeholder.
//
// Fails without the fix: the `guard case .parts = HydrangeaRemoteURLBytes.schemeURL(Array(value.utf8)) else { return nil }`
// line at the head of `publishableCloneURL`'s scheme branch (TransferMessages.swift), removed: `aPasswordWithASlashIs
// NeverPublished` and `everySchemeURLTheNormalisedRemoteRefusesIsNotPublished` fail on the rows named in them.
@Suite("Publishable clone URL: one byte rule for scheme URLs (h3-sdk-fix-7)")
struct PublishableCloneURLRoundSevenTests {
    private func r7Split(_ url: String) -> HydrangeaRemoteURLBytes.Split {
        HydrangeaRemoteURLBytes.schemeURL(Array(url.utf8))
    }

    /// Whether `output` holds any of the `secrets` (by string content; each secret is a made-up placeholder).
    private func r7Leaks(_ output: String?, _ secrets: [String]) -> [String] {
        guard let output else { return [] }
        return secrets.filter { output.contains($0) }
    }

    // MARK: A password holding `/` (or `?`, `#`, a bare `@`) is never published

    /// The scheme-form inputs of round six's normalised-remote table whose wanted value is nil: the published form
    /// refuses them too, and the byte rule says why. (`file://` and `codecommit::` are not published schemes at all;
    /// they are here for the rule's answer only.)
    @Test func everySchemeURLTheNormalisedRemoteRefusesIsNotPublished() {
        for url in [
            "https://user:12/34@forge.test/o/r",
            "https://user:pa?ss@forge.test/o/r",
            "https://user:pa#ss@forge.test/o/r",
            "https://user:pass/word@forge.test/o/r",
            "https://forge.test/a@b/r",
            "https://forge.test?x=1",
            "https://",
        ] {
            #expect(ProjectDescriptor.publishableCloneURL(url) == nil, "\(url)")
            #expect(r7Split(url) == .refused, "\(url)")
        }
        for url in ["file:///srv/r?x", "codecommit::us-east-1://r"] {
            #expect(r7Split(url) == .refused, "\(url)")
        }
    }

    /// Hostile rows with the placeholders spelled out: whatever Foundation does with them, the output holds no byte of
    /// the secret. The rows the byte rule accepts keep the host and the path only.
    @Test func noByteOfASecretIsPublished() {
        let secrets = ["FAKEPASS", "FAKETOKEN", "FAKEQUERY", "FAKEFRAG", "FAKEUSER", "HALF", "SECRET"]
        // Output is exactly this (the rule accepts it and the form is pinned by `HydrangeaWireTests`).
        let exact: [(String, String)] = [
            ("https://FAKETOKEN@forge.test/o/r", "https://forge.test/o/r"),
            ("https://FAKEUSER:FAKEPASS@forge.test/o/r", "https://forge.test/o/r"),
            ("ssh://FAKEUSER:FAKEPASS@host.test/o/r", "ssh://host.test/o/r"),
            ("https://forge.test/o/r?access_token=FAKEQUERY", "https://forge.test/o/r"),
            ("https://forge.test/o/r#FAKEFRAG", "https://forge.test/o/r"),
            ("https://FAKEUSER:FAKEPASS@forge.test/o/r?t=FAKEQUERY#FAKEFRAG", "https://forge.test/o/r"),
            ("git@forge.test:o/r.git?token=FAKEQUERY#FAKEFRAG", "forge.test:o/r.git"),
        ]
        for (url, wanted) in exact {
            let got = ProjectDescriptor.publishableCloneURL(url)
            #expect(got == wanted, "\(url)")
            #expect(r7Leaks(got, secrets).isEmpty, "\(url) leaked \(r7Leaks(got, secrets))")
        }
        // Refused outright, by the byte rule or by an earlier check: a slash, `?`, `#` or `@` inside the password.
        for url in [
            "https://user:FAKEPASS/HALF@forge.test/o/r",
            "https://FAKEPASS/HALF@forge.test/r",
            "ssh://FAKEUSER:FAKEPASS/HALF@host.test/r",
            "https://FAKEUSER:FAKE?PASS@forge.test/o/r",
            "https://FAKEUSER:FAKE#PASS@forge.test/o/r",
            "user:FAKEPASS@forge.test:o/r.git",
        ] {
            let got = ProjectDescriptor.publishableCloneURL(url)
            #expect(got == nil, "\(url)")
            #expect(r7Leaks(got, secrets).isEmpty, "\(url) leaked \(r7Leaks(got, secrets))")
        }
        // Forms the byte rule takes apart but whose Foundation parse is not pinned here (a percent-encoded or bare `@`
        // password, an empty password): nothing or the clean URL, never a byte of the secret.
        for url in [
            "https://FAKEUSER:FAKE%2FPASS@forge.test/o/r",
            "https://FAKEUSER:FAKE%40PASS@forge.test/o/r",
            "https://FAKEUSER:FAKE%3FPASS@forge.test/o/r",
            "https://FAKEUSER:FAKE%23PASS@forge.test/o/r",
            "https://FAKEUSER:FAKE@PASS@forge.test/o/r",
            "https://FAKEUSER:@forge.test/o/r",
        ] {
            let got = ProjectDescriptor.publishableCloneURL(url)
            #expect(got == nil || got == "https://forge.test/o/r", "\(url) gave \(got ?? "nil")")
            #expect(r7Leaks(got, ["FAKE", "PASS", "FAKEUSER"]).isEmpty, "\(url) leaked \(r7Leaks(got, ["FAKE", "PASS", "FAKEUSER"]))")
        }
    }

    // MARK: Honest URLs are unchanged

    // MARK: The rule itself

    // MARK: h3-sdk-fix-8 (S7-1): an `@` after the authority, and the shapes next to it

    /// Percent-encoded `@`, `/`, `?` and `#` in the userinfo are dropped with it (the userinfo is dropped whole, up to
    /// the authority's last literal `@`); the output is the clean URL or nothing, never a byte of the secret. A `@`
    /// after the authority is refused whatever else the URL holds, an encoded one in the path is only a path.
    @Test func anEncodedUserinfoIsDroppedAndNeverPublished() {
        let secrets = ["FAKEPASS", "FAKEHALF", "%2F", "%40", "%3F", "%23"]
        for url in [
            "https://user:FAKEPASS%2FFAKEHALF@forge.test/o/r", "https://user:FAKEPASS%40FAKEHALF@forge.test/o/r",
            "https://user:FAKEPASS%3FFAKEHALF@forge.test/o/r", "https://user:FAKEPASS%23FAKEHALF@forge.test/o/r",
            "https://user%2F12%3F34%23x:FAKEPASS@forge.test/o/r",
            "https://user:FAKEPASS%2F%3F%23%40@forge.test/o/r",
        ] {
            guard case .parts(let parts) = r7Split(url) else {
                Issue.record("\(url) was refused")
                continue
            }
            #expect(String(decoding: parts.hostPort + parts.path, as: UTF8.self) == "forge.test/o/r", "\(url)")
            let got = ProjectDescriptor.publishableCloneURL(url)
            #expect(got == nil || got == "https://forge.test/o/r", "\(url) gave \(got ?? "nil")")
            #expect(r7Leaks(got, secrets).isEmpty, "\(url) leaked \(r7Leaks(got, secrets))")
        }
        // The same secrets with a literal `@` after a `/`: refused, as the review's rows.
        for url in [
            "https://user:FAKEPASS%2F/FAKEHALF?x@forge.test/o/r", "https://user:FAKEPASS/%40?x@forge.test/o/r",
        ] {
            #expect(r7Split(url) == .refused, "\(url)")
            #expect(ProjectDescriptor.publishableCloneURL(url) == nil, "\(url)")
        }
    }

    // MARK: h3-sdk-fix-9 (review sdk-5, S8-10): the stated residual, pinned

}
