import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

// H3 landing 1b, the origin pin (plan section 4): the pure rules. No file, no process, no network. A password in a
// fixture is the marker below; assertions compare a precomputed Boolean, so a failure prints a Boolean and never the
// value. Each test names the one edit that makes it fail.

private let pinMarker = "PIN-FIXTURE-NOT-A-SECRET"

@Suite("Origin pin: the address rules", .serialized)
struct OriginPinRulesTests {
    /// The accepted forms (https, http, ssh://, scp-like with and without a user, a port) have no problem; every refused
    /// form of D-11 has its own problem. Fails with `problem(with:)`'s `.localPath` and `.fileScheme` returning nil
    /// (proof row R19), or its password test deleted.
    @Test(.timeLimit(.minutes(2))) func theAcceptedAddressForms() {
        let accepted = [
            "https://github.com/owner/repo.git", "https://github.com/owner/repo", "http://example.invalid/o/r.git",
            "ssh://git@example.invalid/o/r.git", "git@example.invalid:o/r.git", "example.invalid:o/r.git",
            "https://example.invalid:8443/o/r.git", "ssh://git@example.invalid:2222/o/r.git", "https://user@example.invalid/o/r",
            "git@example.invalid:~owner/repo.git",
        ]
        for address in accepted {
            let problem = HostGitOriginPinRules.problem(with: address)
            #expect(problem == nil, "accepted address refused: \(address) → \(String(describing: problem))")
        }
        let refused: [(String, HostGitPinnedURLProblem)] = [
            ("", .empty), ("-oProxyCommand=x", .startsWithDash), ("https://h/o\nr", .notPlainCharacters),
            ("https://h/o r", .controlCharacter), ("/abs/path/repo.git", .localPath), ("./relative/repo", .localPath),
            ("../up/repo", .localPath), ("~/repo", .localPath), ("nocolonorslash", .localPath), ("c:x", .localPath),
            ("file:///tmp/repo.git", .fileScheme), ("git://example.invalid/o/r", .gitProtocol),
            ("ext::https://example.invalid/x", .remoteHelper), ("ext::sh", .remoteHelper),
            ("ftp://example.invalid/o/r", .unsupportedScheme), ("https:///o/r", .unsupportedScheme),
            ("https://example.invalid", .unsupportedScheme), ("https://example.invalid/", .unsupportedScheme),
            ("ssh://-oProxyCommand=x/r", .unsupportedScheme), ("-host:o/r", .startsWithDash),
            ("user@-host:o/r", .unsupportedScheme),
            ("https://u:\(pinMarker)@example.invalid/o/r", .carriesPassword),
            ("ssh://u:\(pinMarker)@example.invalid/o/r", .carriesPassword),
            ("u:\(pinMarker)@example.invalid:o/r", .carriesPassword),
            ("https://user:notaport/o/r", .carriesPassword),
            ("https://example.invalid/o/r?token=1", .carriesQueryOrFragment),
            ("https://example.invalid/o/r#frag", .carriesQueryOrFragment),
            ("git@example.invalid:o/r?x", .carriesQueryOrFragment),
        ]
        for (address, expected) in refused {
            let actual = HostGitOriginPinRules.problem(with: address)
            let ok = actual == expected
            #expect(ok, "wrong problem for a refused address: expected \(expected), got \(String(describing: actual))")
        }
    }

    /// `withoutPassword` removes the password and keeps the user name, in the scheme form and the scp-like form; an
    /// address without one is returned as it is; one that still cannot be pinned gives nil. Fails with the password cut
    /// removed (the user info returned whole).
    @Test(.timeLimit(.minutes(2))) func aPasswordIsRemovedButTheUserNameKept() {
        #expect(HostGitOriginPinRules.withoutPassword("https://u:\(pinMarker)@example.invalid/o/r") == "https://u@example.invalid/o/r")
        #expect(HostGitOriginPinRules.withoutPassword("https://:\(pinMarker)@example.invalid/o/r") == "https://example.invalid/o/r")
        #expect(HostGitOriginPinRules.withoutPassword("ssh://git:\(pinMarker)@example.invalid/o/r.git") == "ssh://git@example.invalid/o/r.git")
        #expect(HostGitOriginPinRules.withoutPassword("u:\(pinMarker)@example.invalid:o/r") == "u@example.invalid:o/r")
        #expect(HostGitOriginPinRules.withoutPassword("https://example.invalid/o/r") == "https://example.invalid/o/r")
        #expect(HostGitOriginPinRules.withoutPassword("git@example.invalid:o/r.git") == "git@example.invalid:o/r.git")
        #expect(HostGitOriginPinRules.withoutPassword("/a/path") == nil)
        #expect(HostGitOriginPinRules.withoutPassword("https://u:\(pinMarker)@example.invalid/o/r?x=1") == nil)
        for address in ["https://u:\(pinMarker)@example.invalid/o/r", "u:\(pinMarker)@example.invalid:o/r"] {
            let stripped = HostGitOriginPinRules.withoutPassword(address) ?? ""
            let leaked = stripped.contains(pinMarker)
            #expect(!leaked, "the password stayed in the address")
        }
    }

    /// The shown form and the shown host never hold a password, a user name, a query or a fragment (and fall back to
    /// "this address"); an `http` address, which `publishableCloneURL` refuses, is shown the same way. Fails with
    /// `shownForm` returning its argument.
    @Test(.timeLimit(.minutes(2))) func shownFormsNeverHoldAPasswordQueryOrFragment() {
        let inputs = [
            "https://u:\(pinMarker)@github.com/o/r.git?x=1#f", "https://u:\(pinMarker)@github.com/o/r.git",
            "ssh://git:\(pinMarker)@github.com/o/r.git", "u:\(pinMarker)@github.com:o/r.git",
            "http://u:\(pinMarker)@example.invalid/o/r?token=1", "git@github.com:o/r.git", "https://user@github.com/o/r",
            "https://github.com/o/r#frag", "not an address", "", "/some/path",
        ]
        for input in inputs {
            let shown = HostGitOriginPinRules.shownForm(input)
            let leaked = shown.contains(pinMarker) || shown.contains("@") || shown.contains("?") || shown.contains("#")
            #expect(!leaked, "a shown form holds a secret part")
            let host = HostGitOriginPinRules.shownHost(input) ?? ""
            let hostLeaked = host.contains(pinMarker) || host.contains("@") || host.contains("/") || host.contains(":")
            #expect(!hostLeaked, "a shown host holds more than a host")
        }
        #expect(HostGitOriginPinRules.shownForm("http://u:\(pinMarker)@example.invalid/o/r?token=1") == "http://example.invalid/o/r")
        #expect(HostGitOriginPinRules.shownHost("HTTPS://GitHub.COM/o/r") == "github.com")
        #expect(HostGitOriginPinRules.shownHost("git@GitHub.com:o/r.git") == "github.com")
        #expect(HostGitOriginPinRules.shownHost("https://example.invalid:8443/o/r") == "example.invalid")
        #expect(HostGitOriginPinRules.shownHost("not an address") == nil)
        #expect(HostGitOriginPinRules.shownForm("not an address") == "this address")
    }

    /// `isURLShaped`: a remote name (`origin`, `up-stream`, `a/b`), a path (`./x`, `/x`, `../x`), an option, an empty
    /// string, a `<helper>::` form and a name with the colon after a slash are not addresses; `host:path`, scp-like with a
    /// user, `ssh://` and `https://` are. A single-letter host (`c:x`) is decided as git's `url_is_local_not_ssh` decides
    /// it on this platform (no drive-letter rule): an address (an ssh host `c`); the pin's own rule refuses it. Fails
    /// with `isURLShaped` returning true (proof row R5).
    @Test(.timeLimit(.minutes(2))) func addressShapedOperandsAndRemoteNames() {
        for name in ["origin", "up-stream", "a/b", "./x", "/x", "../x", "-x", "", "ext::sh", "a/b:c", ":x", "dev.v2"] {
            #expect(!HostGitOriginPinRules.isURLShaped(name), "a name or path judged an address: \(name)")
        }
        for address in ["host:path", "git@host:o/r", "ssh://h/p", "https://h/p", "http://h/p", "c:x", "u@h:p"] {
            #expect(HostGitOriginPinRules.isURLShaped(address), "an address judged a name: \(address)")
        }
    }

    /// git-lfs's own endpoint for a clone address, the table proof row R10 measured against `git lfs env` (see the
    /// report): https and http strip one trailing `/` and append `.git` unless present, then `/info/lfs`. Fails with the
    /// `.git` rule or the trailing-slash rule removed.
    @Test(.timeLimit(.minutes(2))) func theDerivedLFSEndpointTable() {
        let table: [(String, String?)] = [
            ("https://example.invalid/o/r.git", "https://example.invalid/o/r.git/info/lfs"),
            ("https://example.invalid/o/r", "https://example.invalid/o/r.git/info/lfs"),
            ("https://example.invalid/o/r.git/", "https://example.invalid/o/r.git/info/lfs"),
            ("https://example.invalid/o/r/", "https://example.invalid/o/r.git/info/lfs"),
            ("http://example.invalid/o/r", "http://example.invalid/o/r.git/info/lfs"),
            ("https://user@example.invalid/o/r.git", "https://user@example.invalid/o/r.git/info/lfs"),
            ("https://example.invalid:8443/o/r.git", "https://example.invalid:8443/o/r.git/info/lfs"),
            // R10 (git-lfs 3.5.1, git 2.54.0): for an ssh or scp-like address git-lfs's own endpoint is the https form with
            // an ssh exchange (`git-lfs-authenticate`); passing that https form would drop the ssh sign-in, and passing the
            // address itself keeps it (git-lfs prints a placeholder endpoint without `/info/lfs` and takes the real one from
            // the server's answer). The pin therefore passes the address as it is for these shapes.
            ("ssh://git@example.invalid/o/r.git", "ssh://git@example.invalid/o/r.git"),
            ("git@example.invalid:o/r.git", "git@example.invalid:o/r.git"),
            ("example.invalid:o/r.git", "example.invalid:o/r.git"),
            ("git://example.invalid/o/r", nil),
        ]
        for (address, expected) in table {
            let actual = HostGitOriginPinRules.derivedLFSEndpoint(for: address)
            let ok = actual == expected
            #expect(ok, "derived endpoint of \(address): expected \(String(describing: expected)), got \(String(describing: actual))")
        }
    }

    /// The exact argv of every pinned network call (table 1.3, rows 1, 2, 5 to 9): every operand after
    /// `--end-of-options`, the address, never a remote name. Fails with the push built with the pin's name (proof row R12)
    /// or the tracking ref spelled differently.
    @Test(.timeLimit(.minutes(2))) func theArgumentsOfEveryPinnedCall() {
        let pin = HostGitOriginPin(
            projectID: ProjectID(rawValue: "p"), name: "origin", fetchURL: "https://example.invalid/o/r.git",
            pushURL: "ssh://git@example.invalid/o/r.git", source: .confirmed, confirmedOnDeviceID: "d")
        #expect(HostGitOriginPinArguments.push(pin, source: "HEAD", branch: "chat")
            == ["push", "--no-follow-tags", "--end-of-options", "ssh://git@example.invalid/o/r.git", "HEAD:refs/heads/chat"])
        #expect(HostGitOriginPinArguments.lsRemoteHead(pin, branch: "chat")
            == ["ls-remote", "--heads", "--end-of-options", "https://example.invalid/o/r.git", "refs/heads/chat"])
        #expect(HostGitOriginPinArguments.fetchBranch(pin, branch: "chat")
            == ["fetch", "--end-of-options", "https://example.invalid/o/r.git", "+refs/heads/chat:refs/remotes/origin/chat",
                "+refs/heads/chat:refs/nucleic/pin-pushed/chat"])
        #expect(HostGitOriginPinArguments.fetchAll(pin, prune: true)
            == ["fetch", "--prune", "--end-of-options", "https://example.invalid/o/r.git", "+refs/heads/*:refs/remotes/origin/*",
                "+refs/heads/*:refs/nucleic/pin-pushed/*"])
        #expect(HostGitOriginPinArguments.fetchAll(pin, prune: false)
            == ["fetch", "--end-of-options", "https://example.invalid/o/r.git", "+refs/heads/*:refs/remotes/origin/*",
                "+refs/heads/*:refs/nucleic/pin-pushed/*"])
        #expect(HostGitOriginPinArguments.trackingRef(pin, branch: "chat") == "refs/remotes/origin/chat")
        // F8: the app's own record of "pushed at the pin" is in a namespace of its own, never `refs/remotes/<name>/…`.
        #expect(HostGitOriginPinArguments.pushedRef(branch: "chat") == "refs/nucleic/pin-pushed/chat")
        #expect(HostGitOriginPinArguments.updatePushedRef(branch: "chat", commit: "abc")
            == ["update-ref", "--no-deref", "--end-of-options", "refs/nucleic/pin-pushed/chat", "abc"])
        #expect(pin.effectivePushURL == "ssh://git@example.invalid/o/r.git")
        var plain = pin
        plain.pushURL = nil
        #expect(plain.effectivePushURL == plain.fetchURL)
    }
}
