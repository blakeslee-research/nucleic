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
