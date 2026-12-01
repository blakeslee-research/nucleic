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

    @Test func aPasswordWithASlashIsNeverPublished() {
        for url in [
            "https://user:12/34@forge.test/o/r",
            "https://tok/en@forge.test/r",
            "ssh://u:p/q@host.test/r",
            "https://user:pa?ss@forge.test/o/r",
            "https://user:pa#ss@forge.test/o/r",
            "https://forge.test/a@b/r",
        ] {
            #expect(ProjectDescriptor.publishableCloneURL(url) == nil, "\(url)")
        }
    }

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

    /// The cut is by BYTES: a `/` followed by a combining mark is one grapheme cluster, and a search by `Character`
    /// would not see that slash.
    @Test func theCutIsByBytesNotByGraphemeClusters() {
        let url = "https://user:FAKEPASS/\u{301}HALF@forge.test/o/r"
        #expect(r7Split(url) == .refused)
        #expect(ProjectDescriptor.publishableCloneURL(url) == nil)
        let slashAfterMark = "https://user:FAKEPASS\u{301}/HALF@forge.test/o/r"
        #expect(r7Split(slashAfterMark) == .refused)
        #expect(ProjectDescriptor.publishableCloneURL(slashAfterMark) == nil)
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

    /// The published rows of `HydrangeaWireTests.publishableForgeCloneURLsStripEveryCredentialSurface`, the rejected
    /// rows of its neighbours, and the honest forms the plan lists, each value derived by reading the code as it was
    /// before this round. A URL with no userinfo, query or fragment (the rows of the first table) gives exactly what it
    /// gave.
    @Test func honestURLsAreUnchanged() {
        let unchanged: [(String, String?)] = [
            ("https://forge.test/o/r", "https://forge.test/o/r"),
            ("https://forge.test/o/r.git", "https://forge.test/o/r.git"),
            ("https://forge.test/o/r/", "https://forge.test/o/r/"),
            ("https://forge.test:8443/o/r.git", "https://forge.test:8443/o/r.git"),
            ("ssh://forge.example/team/repo.git", "ssh://forge.example/team/repo.git"),
            ("ssh://forge.example:2222/repo.git", "ssh://forge.example:2222/repo.git"),
            ("git://forge.example/team/repo.git", "git://forge.example/team/repo.git"),
            ("ssh://[2001:db8::1]/repo.git", "ssh://[2001:db8::1]/repo.git"),
            ("ssh://[2001:db8:0:0:0:0:0:1]/repo.git", "ssh://[2001:db8:0:0:0:0:0:1]/repo.git"),
            ("https://10.0.0.5/repo.git", "https://10.0.0.5/repo.git"),
            ("https://192.168.1.10/repo.git", "https://192.168.1.10/repo.git"),
            ("ssh://169.254.10.20/repo.git", "ssh://169.254.10.20/repo.git"),
            // scp-like.
            ("forge.test:o/r.git", "forge.test:o/r.git"),
            ("forge.example:/srv/git/repo.git", "forge.example:/srv/git/repo.git"),
            ("forge.enterprise.test:/srv/git/repo.git", "forge.enterprise.test:/srv/git/repo.git"),
            ("192.0.2.10:/srv/repo.git", "192.0.2.10:/srv/repo.git"),
            ("git@forge.example:team/repo.git", "forge.example:team/repo.git"),
            // Userinfo, query and fragment stripped, as before (`HydrangeaWireTests`).
            ("ssh://git@forge.test/o/r.git", "ssh://forge.test/o/r.git"),
            ("https://user:token@forge.example:8443/team/repo.git?access_token=secret#fragment",
             "https://forge.example:8443/team/repo.git"),
            ("ssh://git:password@forge.example/team/repo.git?credential=secret#fragment",
             "ssh://forge.example/team/repo.git"),
            ("git://forge.example/team/repo.git?credential=secret#fragment", "git://forge.example/team/repo.git"),
            ("git@forge.enterprise.test:team/repo.git?credential=secret#fragment",
             "forge.enterprise.test:team/repo.git"),
            // Not published, as before: an `@` in an scp path or a password without a way to tell, local forms,
            // forms with no path, reserved hosts.
            ("user:pw@forge.enterprise.test:team/repo.git", nil),
            ("git@forge.enterprise.test:team/repo@mirror.git", nil),
            ("file:///tmp/repo.git", nil), ("/tmp/repo.git", nil), ("../repo.git", nil), ("./repo.git", nil),
            ("~/repo.git", nil), ("C:repo.git", nil), ("https:///repo.git", nil),
            ("https://forge.example", nil), ("https://forge.example/", nil), ("https://forge.example/%ZZ", nil),
            ("https://localhost/repo.git", nil), ("ssh://[::1]/repo.git", nil), ("ssh://127.0.0.1/repo.git", nil),
            ("host:", nil), ("ext::payload", nil), ("127.0.0.1:/abs", nil),
        ]
        for (url, wanted) in unchanged {
            #expect(ProjectDescriptor.publishableCloneURL(url) == wanted, "\(url)")
        }
        // A scheme or a host spelled in capitals: the output is what URLComponents makes of it, so the check is by
        // spelling-insensitive comparison (the shape is the pin; both platforms keep the input's case or fold it).
        for url in ["HTTPS://forge.test/o/r", "SSH://forge.test/o/r", "https://Forge.Test/o/r"] {
            let got = ProjectDescriptor.publishableCloneURL(url)
            #expect(got?.lowercased() == url.lowercased(), "\(url) gave \(got ?? "nil")")
        }
    }

    // MARK: The rule itself

    @Test func theByteRuleSplitsAnHonestSchemeURL() {
        let table: [(url: String, scheme: String, isFile: Bool, hostPort: String, path: String)] = [
            ("https://user:tok@forge.test:8443/o/r.git?q=1#f", "https", false, "forge.test:8443", "/o/r.git"),
            ("https://forge.test/o/r", "https", false, "forge.test", "/o/r"),
            ("https://forge.test", "https", false, "forge.test", ""),
            ("https://user:pa@ss@forge.test/o/r", "https", false, "forge.test", "/o/r"),
            ("ssh://git@forge.test:22/o/r.git", "ssh", false, "forge.test:22", "/o/r.git"),
            ("ssh://[::1]:22/o/r.git", "ssh", false, "[::1]:22", "/o/r.git"),
            ("persistent-https://forge.test/o/r", "persistent-https", false, "forge.test", "/o/r"),
            ("FILE:///srv/repos/r.git", "FILE", true, "", "/srv/repos/r.git"),
            ("file://localhost/srv/r", "file", true, "localhost", "/srv/r"),
            ("file:///srv/with@at/r", "file", true, "", "/srv/with@at/r"),
        ]
        for row in table {
            guard case .parts(let parts) = r7Split(row.url) else {
                Issue.record("\(row.url) was not taken apart: \(r7Split(row.url))")
                continue
            }
            #expect(String(decoding: parts.scheme, as: UTF8.self) == row.scheme, "\(row.url)")
            #expect(parts.isFile == row.isFile, "\(row.url)")
            #expect(String(decoding: parts.hostPort, as: UTF8.self) == row.hostPort, "\(row.url)")
            #expect(String(decoding: parts.path, as: UTF8.self) == row.path, "\(row.url)")
        }
    }

    @Test func theByteRuleLeavesWhatIsNotASchemeURLToTheCaller() {
        for url in ["git@forge.test:o/r.git", "forge.test:o/r", "/srv/repos/r.git", "../other", "ext::ssh host %S", "", "C:\\r"] {
            #expect(r7Split(url) == .notSchemeURL, "\(url.debugDescription)")
        }
    }

    @Test func theByteRuleRefusesWhatCannotBeTakenApartSafely() {
        for url in [
            "1http://forge.test/r", "ht tp://forge.test/r", "://forge.test/r", "-x://forge.test/r",
            "https://user:pass@/o/r", "https://:8443/o/r", "https://forge.test:80a/o/r",
            "https://[]/o/r", "https://[::1/o/r", "https://[::1]x/o/r", "https://[zz::1]/o/r",
            "https://for ge.test/o/r", "https://forge.test/o/r@x", "https://forge.test/o/r@x?q=1",
            "file://host:x/srv/r", "file:///srv/r#frag", "file:///srv/r?x=1",
        ] {
            #expect(r7Split(url) == .refused, "\(url)")
        }
        // h3-sdk-fix-8 (S7-1, class T): an `@` that is only in the query (or the fragment) used to be cut away with it
        // (accepted, host and path only). It can be the end of a userinfo whose password holds `/` (`https://user:12/34?x@
        // forge.test/o/r`), so it refuses now, checked before anything is cut.
        for url in ["https://forge.test/o/r?a@b", "https://forge.test/o/r#a@b", "https://forge.test/o/r?a=1#b@c"] {
            #expect(r7Split(url) == .refused, "\(url)")
        }
    }

    // MARK: h3-sdk-fix-8 (S7-1): an `@` after the authority, and the shapes next to it

    /// The review's leaking shapes: the password holds `/` and then `?` or `#` before its `@`, so the "authority" ends
    /// early at the `/` and the cut at `?`/`#` used to hide the `@`. Both outputs must be nil (the byte rule, the
    /// published clone URL), so no half of the placeholder secret reaches a peer. Fails without the fix: the
    /// `fullPath.contains(at)` guard in `HydrangeaRemoteURLBytes.schemeURL` made to look at the cut path.
    @Test func aSlashInAPasswordThenAQueryOrFragmentIsNeverPublished() {
        let secrets = ["FAKEPASS", "FAKEHALF", "FAKETOK", "user:12", "12/34", "tok/en"]
        for url in [
            "https://user:12/34?x@forge.test/o/r",
            "https://user:12/34#x@forge.test/o/r",
            "https://tok/en#x@forge.test/r",
            "https://tok/en?x@forge.test/r",
            "ssh://user:12/34?x@host.test/o/r",
            "git://user:12/FAKEPASS?FAKEHALF@host.test/o/r",
            "https://FAKETOK/FAKEHALF#x@forge.test/o/r",
            "https://user:12/34?a=1#b@forge.test/o/r",
            "https://user:12/34/more/segments?x@forge.test/o/r",
        ] {
            #expect(r7Split(url) == .refused, "\(url)")
            let got = ProjectDescriptor.publishableCloneURL(url)
            #expect(got == nil, "\(url) gave \(got ?? "nil")")
            #expect(r7Leaks(got, secrets).isEmpty, "\(url) leaked \(r7Leaks(got, secrets))")
        }
    }

    /// Shapes beside it, closed by the same reasoning (a value is only taken apart when every reader of it agrees on
    /// where the authority ends and what the userinfo is): a backslash (a reader may take it for `/`); a second `//`;
    /// a control byte, NUL or space; an authority that is empty or only userinfo; a `%` in the host; `file` with a
    /// userinfo. Each row is refused by the byte rule, so no output of any caller can hold a byte of the secret.
    @Test func theShapesNextToItAreRefused() {
        for url in [
            // A backslash before, in or after the authority's end.
            "https://user\\12/34?x@forge.test/o/r", "https://user:12\\34?x@forge.test/o/r",
            "https://user:12\\34@forge.test/o/r", "https://forge.test\\o/r", "https://forge.test/o\\r",
            "https://FAKEPASS\\HALF/x@forge.test/o/r",
            // A second `//` (after the authority, or as an empty userinfo/host).
            "https://user:12//34?x@forge.test/o/r", "https://user://FAKEPASS@forge.test/o/r",
            "https:////forge.test@x/o/r", "https://user:12/34//x@forge.test/o/r",
            // Control bytes, a NUL, spaces (the callers already refuse them; the rule does not rely on that).
            "https://user:12/34\u{1}?x@forge.test/o/r", "https://user:12/34\t?x@forge.test/o/r",
            "https://forge.test/o/r\u{0}?x@y", "https://forge.test/o/r\u{7F}", "https://forge.test/o r",
            "https://user:12 /34?x@forge.test/o/r", "https://forge.test/o/r\n", "https://forge.test/o/r\r?x@y",
            // An authority that is empty or only userinfo.
            "https://", "https:///o/r", "https://@/o/r", "https://user@/o/r", "https://user:FAKEPASS@/o/r",
            "https://user:FAKEPASS@", "https://@", "https://:/o/r", "https://:12/34?x@forge.test/o/r",
            // A `%` in the host (an encoded userinfo that no `@` ends), and in a port.
            "https://user%3A12%2F34%3Fx%40forge.test/o/r", "https://FAKE%2FPASS%40forge.test/o/r",
            "https://forge.test%2F/o/r", "https://forge.test:%38/o/r",
            // `file` has no userinfo.
            "file://user@host/srv/r", "file://user:FAKEPASS@host/srv/r", "file://@/srv/r",
        ] {
            #expect(r7Split(url) == .refused, "\(url.debugDescription)")
            let got = ProjectDescriptor.publishableCloneURL(url)
            #expect(got == nil, "\(url.debugDescription) gave \(got ?? "nil")")
        }
    }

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

    /// `file`: an `@` in a folder name is still a folder name (round seven's row, unchanged), and a `file` URL with a
    /// space in its folder name is still taken apart (the rule's space check is for the other schemes).
    @Test func aFileURLKeepsItsFolderNames() {
        for (url, wanted) in [
            ("file:///srv/with@at/r", "/srv/with@at/r"),
            ("file:///Users/me/Library/Application Support/r.git", "/Users/me/Library/Application Support/r.git"),
            ("file://localhost/srv/r", "localhost/srv/r"),
        ] {
            guard case .parts(let parts) = r7Split(url) else {
                Issue.record("\(url) was refused")
                continue
            }
            #expect(parts.isFile, "\(url)")
            #expect(String(decoding: parts.hostPort + parts.path, as: UTF8.self) == wanted, "\(url)")
        }
    }

    // MARK: h3-sdk-fix-9 (review sdk-5, S8-10): the stated residual, pinned

    /// A password in a URL with no `@` cannot be told from a host and a port, so it is published as it is (the residual
    /// `publishableCloneURL`'s doc states). Pinned so that a later tightening is noticed and the doc changed with it.
    @Test func aPasswordInAURLWithNoAtIsPublishedAsItIs() {
        #expect(ProjectDescriptor.publishableCloneURL("https://user:12345/o/r") == "https://user:12345/o/r")
    }
}
