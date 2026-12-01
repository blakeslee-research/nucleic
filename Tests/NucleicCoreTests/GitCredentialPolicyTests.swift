import Foundation
import Testing

@testable import NucleicCore

@Suite("Git credential policy")
struct GitCredentialPolicyTests {
    init() { TestProcessGuards.install() }  // round 6f (int-5a item l): the isolated data root and git settings

    // MARK: - Subcommand extraction

    @Test func findsBareSubcommand() {
        #expect(GitCredentialPolicy.subcommand(of: ["commit", "-m", "x"]) == "commit")
    }

    /// `-c` and `-C` consume the next argv entry, so a naive scan would return the *value*.
    @Test func skipsGlobalOptionsThatTakeASeparateValue() {
        #expect(GitCredentialPolicy.subcommand(of: ["-c", "core.pager=less", "log"]) == "log")
        #expect(GitCredentialPolicy.subcommand(of: ["-C", "/tmp/repo", "status"]) == "status")
        #expect(
            GitCredentialPolicy.subcommand(
                of: ["-c", "user.name=Nucleic", "-c", "commit.gpgsign=true", "merge", "topic"])
                == "merge")
    }

    /// The inline form carries its value, so it must NOT eat the following argument.
    @Test func handlesInlineGlobalOptions() {
        #expect(GitCredentialPolicy.subcommand(of: ["--git-dir=/tmp/r/.git", "fetch"]) == "fetch")
        #expect(GitCredentialPolicy.subcommand(of: ["--no-pager", "diff"]) == "diff")
    }

    @Test func noSubcommandIsNil() {
        #expect(GitCredentialPolicy.subcommand(of: []) == nil)
        #expect(GitCredentialPolicy.subcommand(of: ["--version"]) == nil)
    }

    // MARK: - Classification

    @Test func commitProducingVerbsNeedSigning() {
        for verb in ["commit", "merge", "rebase", "cherry-pick", "revert", "am", "commit-tree",
                     "stash"] {
            #expect(
                GitCredentialPolicy.classify([verb]) == .signing,
                "\(verb) should need signing")
        }
    }

    @Test func remoteVerbsNeedTransport() {
        for verb in ["clone", "fetch", "push", "ls-remote", "submodule"] {
            #expect(
                GitCredentialPolicy.classify([verb]) == .transport,
                "\(verb) should need transport")
        }
    }

    /// `pull` fetches *and* can write a merge commit.
    @Test func pullNeedsBoth() {
        #expect(GitCredentialPolicy.classify(["pull"]) == [.transport, .signing])
    }

    /// Read-only git is the hot path — it must never trigger a Keychain read or a temp key write.
    @Test func readOnlyVerbsNeedNothing() {
        for verb in ["rev-parse", "status", "diff", "log", "cat-file", "symbolic-ref", "worktree",
                     "checkout", "branch", "add", "reset"] {
            #expect(
                GitCredentialPolicy.classify([verb]).isEmpty,
                "\(verb) should need nothing")
        }
    }

    /// An unrecognized verb is read-only until proven otherwise, so new plumbing can't silently
    /// start writing temp keys.
    @Test func unknownVerbNeedsNothing() {
        #expect(GitCredentialPolicy.classify(["some-future-plumbing"]).isEmpty)
    }

    @Test func onlyRemoteUpdateTouchesTheNetwork() {
        #expect(GitCredentialPolicy.classify(["remote", "-v"]).isEmpty)
        #expect(GitCredentialPolicy.classify(["remote", "add", "origin", "x"]).isEmpty)
        #expect(GitCredentialPolicy.classify(["remote", "update"]) == .transport)
    }

    /// Listing and deleting tags doesn't sign; creating one can.
    @Test func tagSignsOnlyWhenWriting() {
        #expect(GitCredentialPolicy.classify(["tag", "-l"]).isEmpty)
        #expect(GitCredentialPolicy.classify(["tag", "--list"]).isEmpty)
        #expect(GitCredentialPolicy.classify(["tag", "-d", "v1"]).isEmpty)
        #expect(GitCredentialPolicy.classify(["tag", "-a", "v1", "-m", "x"]) == .signing)
    }

    /// Verification invokes `gpg.ssh.program`, which is exactly the hook a 1Password user's global
    /// config points at `op-ssh-sign` — so it needs pinning too.
    @Test func verificationNeedsSigningConfig() {
        #expect(GitCredentialPolicy.classify(["verify-commit", "HEAD"]) == .signing)
        #expect(GitCredentialPolicy.classify(["verify-tag", "v1"]) == .signing)
    }

    @Test func classificationSeesPastGlobalOptions() {
        #expect(
            GitCredentialPolicy.classify(["-c", "core.quotePath=false", "push", "origin", "main"])
                == .transport)
    }

    // MARK: - Deference to explicit call sites

    /// `provisionHost` signals itself with `GIT_CONFIG_COUNT`. Re-provisioning would write a second
    /// temp key and buy nothing.
    @Test func envAlreadyProvisionedIsLeftAlone() {
        let env = ["GIT_CONFIG_COUNT": "5", "GIT_CONFIG_KEY_0": "gpg.format"]
        let resolved = GitCredentialPolicy.resolve(args: ["push", "origin", "main"], env: env)
        defer { resolved.cleanup() }
        #expect(resolved.args == ["push", "origin", "main"])
        #expect(resolved.env == env)
    }

    /// `commitConfig` signals itself with `-c user.signingkey=…`.
    @Test func signingArgsAlreadyProvisionedAreLeftAlone() {
        let args = ["-c", "gpg.format=ssh", "-c", "user.signingkey=/tmp/k", "commit", "-m", "x"]
        let resolved = GitCredentialPolicy.resolve(args: args, env: [:])
        defer { resolved.cleanup() }
        #expect(resolved.args == args)
    }

    /// …and with `-c commit.gpgsign=false` when it has decided *not* to sign. That decision must
    /// stand: re-deriving it is wasted work, and letting the generic path layer `.ambient` on top of
    /// a deliberate `.forceOff` would reintroduce the host key on the nvrsion trunk.
    @Test func deliberatelyUnsignedIsLeftAlone() {
        let args = ["-c", "commit.gpgsign=false", "merge", "--no-edit", "main"]
        let resolved = GitCredentialPolicy.resolve(args: args, env: [:])
        defer { resolved.cleanup() }
        #expect(resolved.args == args)
    }

    /// Read-only git short-circuits before any credential resolution.
    @Test func readOnlyResolvesToItsInput() {
        let resolved = GitCredentialPolicy.resolve(args: ["rev-parse", "HEAD"], env: [:])
        defer { resolved.cleanup() }
        #expect(resolved.args == ["rev-parse", "HEAD"])
        #expect(resolved.env.isEmpty)
    }

    // MARK: - The GitRunner gate
    //
    // A marker resolver stands in for the real one so these assert the *gate*, not the ambient
    // Managed Git config: on a machine with no managed key the real resolver returns its input in
    // every case below, and the tests would pass without testing anything.

    private static let marker: @Sendable ([String], [String: String]) -> (
        args: [String], env: [String: String], cleanup: @Sendable () -> Void
    ) = { args, _ in (args + ["SPLICED"], ["SPLICED": "1"], {}) }

    @Test func managedGitRunnerSplices() {
        let resolved = GitRunner().withCredentials(
            ["commit", "-m", "x"], [:], resolve: Self.marker)
        #expect(resolved.args.contains("SPLICED"))
        #expect(resolved.env["SPLICED"] == "1")
    }

    /// `.inherit` is the opt-out for a command genuinely acting on the user's behalf.
    @Test func inheritRunnerDoesNotSplice() {
        let resolved = GitRunner(executable: "git", credentialPolicy: .inherit)
            .withCredentials(["commit", "-m", "x"], [:], resolve: Self.marker)
        #expect(resolved.args == ["commit", "-m", "x"])
        #expect(resolved.env.isEmpty)
    }

    /// `openPullRequest` runs `gh` through a `GitRunner`. The splice emits *git* global options, so
    /// it must not reach a different binary even if a subcommand name happens to collide.
    @Test func nonGitExecutableIsNeverSpliced() {
        for exe in ["gh", "/opt/homebrew/bin/gh"] {
            let resolved = GitRunner(executable: exe)
                .withCredentials(["pr", "merge", "7"], [:], resolve: Self.marker)
            #expect(resolved.args == ["pr", "merge", "7"], "\(exe) should not be spliced")
            #expect(resolved.env.isEmpty)
        }
    }

    /// …but an absolute path to git still is.
    @Test func absoluteGitPathIsStillSpliced() {
        let resolved = GitRunner(executable: "/usr/bin/git")
            .withCredentials(["push"], [:], resolve: Self.marker)
        #expect(resolved.args.contains("SPLICED"))
    }
}
