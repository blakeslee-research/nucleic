// H3 landing 1, round 6f, W5 (.orchestra-notes/h3-6f-w5.md), finding D-1: the app's `TransferGitProbe` normalises a remote
// as the package does since h3-sdk-fix-6-r2 (review sdk-3 F-1): host and path only, cut on bytes, nil for anything that
// cannot be taken apart without the risk of keeping a secret. Every "token" below is an obviously made-up placeholder.
// Real git only in a throwaway repository under the temporary folder (`GitTestRepo`), never the user's.
import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

@Suite("H3 round 6f (W5): the normalised remote keeps host and path only", .localGitTransport)
struct TransferGitRoundSixFTests {
    /// The package's table (hydrangea/Tests/HydrangeaCoreTests/HostGitRunnerRoundSixTests.swift), copied: every form the
    /// review lists, and the forms the function handles explicitly. No output holds a query, a fragment, a user, a password
    /// or a token. Fails before this round: the first six rows kept `?private_token=…`, `#tok=…` and `ss@` (the old
    /// `normalizeRemote` algorithm).
    @Test func theNormalisedRemoteKeepsHostAndPathOnly() {
        let table: [(String, String?)] = [
            // The review's leaking inputs.
            ("https://forge.test/o/r.git?private_token=MADEUP123", "forge.test/o/r"),
            ("https://forge.test/o/r.git#tok=MADEUP", "forge.test/o/r"),
            ("https://user:pa@ss@forge.test/o/r.git", "forge.test/o/r"),
            ("forge.test:o/r.git?access_token=MADEUP", "forge.test:o/r"),
            ("git@forge.test:o/r.git?access_token=MADEUP", "forge.test/o/r"),
            ("https://h/r.git?a=1#b", "h/r"),
            // The review's forms that were already stripped: unchanged.
            ("https://user:MADEUP@forge.test/o/r.git", "forge.test/o/r"),
            ("https://MADEUPTOKEN@forge.test/o/r.git", "forge.test/o/r"),
            ("https://x-access-token:MADEUP@github.com/o/r.git", "github.com/o/r"),
            ("https://us%40er:MADEUP@forge.test/o/r.git", "forge.test/o/r"),
            ("ssh://git@forge.test:22/o/r.git", "forge.test:22/o/r"),
            ("git@github.com:me/Proj.git", "github.com/me/proj"),
            // Honest forms, exactly as before.
            ("https://github.com/me/proj/", "github.com/me/proj"), ("https://GitHub.com/Me/Proj.git", "github.com/me/proj"),
            ("git://forge.test/o/r.git", "forge.test/o/r"), ("http://forge.test/o/r", "forge.test/o/r"),
            ("https://forge.test:8443/o/r.git", "forge.test:8443/o/r"), ("ssh://[::1]:22/o/r.git", "[::1]:22/o/r"),
            ("file:///srv/repos/r.git", "/srv/repos/r"), ("file://localhost/srv/r", "localhost/srv/r"),
            ("/srv/repos/r.git", "/srv/repos/r"), ("../other", "../other"), ("forge.test:o/r.git", "forge.test:o/r"),
            ("persistent-https://forge.test/o/r", "forge.test/o/r"), ("https://forge.test", "forge.test"),
            ("  https://forge.test/o/r.git\n", "forge.test/o/r"), ("https://forge.test/o/r.git/", "forge.test/o/r.git"),
            ("https://ex\u{C4}mple.test/\u{D6}/r.git", "ex\u{E4}mple.test/\u{F6}/r"), ("ssh://host:/r", "host:/r"),
            ("git@host:", "host"), ("C:\\repos\\r.git", "c:\\repos\\r"), ("git@forge.test:o/a@b.git", "forge.test/o/a@b"),
            // Deliberately different from before (no secret possible, or a better reading).
            ("/Users/me/@work/r", "/users/me/@work/r"),
            ("a@b@host:path", "host/path"),
            // Round 6h (class T; the package's h3-sdk-fix-8, S7-1): an `@` anywhere after the authority of a scheme URL
            // refuses now, query and fragment included (it can end a userinfo whose password holds `/`, `?` or `#`).
            // Was "forge.test/o/r".
            ("https://forge.test/o/r?u=a@b", nil), ("https://forge.test/o/r#a@b", nil),
            ("https://forge.test/o/r?a=1#b@c", nil),
            // Round 6h (S7-1): the review's leaking shapes (a password holding `/`, then `?` or `#`, before its `@`).
            // Before this round the first gave "user:12/34". Placeholders only.
            ("https://user:12/34?x@forge.test/o/r", nil), ("https://user:12/34#x@forge.test/o/r", nil),
            ("https://tok/en#x@forge.test/r", nil), ("https://tok/en?x@forge.test/r", nil),
            ("ssh://user:12/34?x@host.test/o/r", nil), ("git://user:12/FAKEPASS?FAKEHALF@host.test/o/r", nil),
            ("https://FAKETOK/FAKEHALF#x@forge.test/o/r", nil), ("https://user:12/34?a=1#b@forge.test/o/r", nil),
            ("https://user:12/34/more/segments?x@forge.test/o/r", nil),
            // Round 6h (S7-1): the shapes next to it. A backslash anywhere.
            ("https://user\\12/34?x@forge.test/o/r", nil), ("https://user:12\\34?x@forge.test/o/r", nil),
            ("https://user:12\\34@forge.test/o/r", nil), ("https://forge.test\\o/r", nil), ("https://forge.test/o\\r", nil),
            ("https://FAKEPASS\\HALF/x@forge.test/o/r", nil),
            // A second `//`.
            ("https://user:12//34?x@forge.test/o/r", nil), ("https://user://FAKEPASS@forge.test/o/r", nil),
            ("https:////forge.test@x/o/r", nil), ("https://user:12/34//x@forge.test/o/r", nil),
            // Control bytes, NUL, DEL, a space inside the value (surrounding white space is trimmed, as before).
            ("https://user:12/34\u{1}?x@forge.test/o/r", nil), ("https://user:12/34\t?x@forge.test/o/r", nil),
            ("https://forge.test/o/r\u{0}?x@y", nil), ("https://forge.test/o/r\u{7F}", nil), ("https://forge.test/o r", nil),
            ("https://user:12 /34?x@forge.test/o/r", nil), ("https://forge.test/o/r\r?x@y", nil),
            // An authority that is empty or only userinfo.
            ("https:///o/r", nil), ("https://@/o/r", nil), ("https://user@/o/r", nil), ("https://user:FAKEPASS@/o/r", nil),
            ("https://user:FAKEPASS@", nil), ("https://@", nil), ("https://:/o/r", nil),
            ("https://:12/34?x@forge.test/o/r", nil),
            // A `%` in the host (an encoded userinfo no `@` ends) or in a port.
            ("https://user%3A12%2F34%3Fx%40forge.test/o/r", nil), ("https://FAKE%2FPASS%40forge.test/o/r", nil),
            ("https://forge.test%2F/o/r", nil), ("https://forge.test:%38/o/r", nil),
            // `file` has no userinfo.
            ("file://user@host/srv/r", nil), ("file://user:FAKEPASS@host/srv/r", nil), ("file://@/srv/r", nil),
            // An encoded userinfo is dropped whole, up to the authority's last literal `@`.
            ("https://user:FAKEPASS%2FFAKEHALF@forge.test/o/r", "forge.test/o/r"),
            ("https://user:FAKEPASS%40FAKEHALF@forge.test/o/r", "forge.test/o/r"),
            ("https://user:FAKEPASS%3FFAKEHALF@forge.test/o/r", "forge.test/o/r"),
            ("https://user:FAKEPASS%23FAKEHALF@forge.test/o/r", "forge.test/o/r"),
            ("https://user%2F12%3F34%23x:FAKEPASS@forge.test/o/r", "forge.test/o/r"),
            ("https://user:FAKEPASS%2F%3F%23%40@forge.test/o/r", "forge.test/o/r"),
            ("https://user:FAKEPASS%2F/FAKEHALF?x@forge.test/o/r", nil), ("https://user:FAKEPASS/%40?x@forge.test/o/r", nil),
            // `file` keeps its folder names (an `@` and a space there are names).
            ("file:///srv/with@at/r", "/srv/with@at/r"),
            ("file:///Users/me/Library/Application Support/r.git", "/users/me/library/application support/r"),
            // Nothing: cannot be taken apart without the risk of keeping a secret, or not a remote at all.
            ("user:MADEUP@forge.test/o/r.git", nil), ("user:MADEUP@forge.test:o/r.git", nil),
            ("https://user:12/34@forge.test/o/r", nil), ("https://user:pa?ss@forge.test/o/r", nil),
            ("https://user:pa#ss@forge.test/o/r", nil), ("https://user:pass/word@forge.test/o/r", nil),
            ("https://forge.test/a@b/r", nil), ("https://forge.test?x=1", nil), ("/repos/c#/r", nil),
            ("file:///srv/r?x", nil), ("ext::ssh -i key host %S 'repo'", nil), ("codecommit::us-east-1://r", nil),
            ("git@[::1]:o/r", nil), ("", nil), ("   ", nil), ("https://", nil), ("https://forge.test/o/r\u{7}", nil),
        ]
        for (input, wanted) in table {
            let got = TransferGitProbe.normalizedRemote(input)
            #expect(got == wanted, "\(input.debugDescription)")
            // The public spelling keeps its signature: nil reads as "".
            #expect(TransferGitProbe.normalizeRemote(input) == (wanted ?? ""), "\(input.debugDescription)")
            for secret in ["madeup", "ss@", "?", "#", "token"] where got?.contains(secret) == true {
                Issue.record("\(input.debugDescription) kept \(secret.debugDescription)")
            }
        }
    }

    /// `repoIdentity` reads the origin through the same function: a placeholder token in the origin's query never reaches
    /// the identity a manifest sends to peers, and an origin that cannot be taken apart safely gives no remote at all.
    /// Fails before this round: the identity was `forge.test/o/r.git?private_token=madeup123`.
    @Test func theIdentityNeverCarriesAQueryToken() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        try await repo.run(["remote", "add", "origin", "https://forge.test/o/r.git?private_token=MADEUP123"])
        let identity = try await TransferGitProbe().repoIdentity(rootPath: repo.root)
        #expect(identity.normalizedRemote == "forge.test/o/r")

        try await repo.run(["remote", "set-url", "origin", "https://user:pass/word@forge.test/o/r"])
        let unsafe = try await TransferGitProbe().repoIdentity(rootPath: repo.root)
        #expect(unsafe.normalizedRemote == nil)
        #expect(unsafe.rootCommitSHA == (try await repo.revParse("HEAD")))
    }
}
