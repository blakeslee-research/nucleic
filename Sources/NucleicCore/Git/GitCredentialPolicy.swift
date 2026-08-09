import Foundation

/// What credential material a single `git` invocation needs, derived from its argv.
///
/// A `pull` is both — it fetches (transport) and can write a merge commit (signing) — so this is an
/// option set rather than an enum.
public struct GitCredentialNeed: OptionSet, Sendable, Equatable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Creates or verifies a signature: needs the Managed Git signing config (`gpg.format=ssh`,
    /// `gpg.ssh.program`, `user.signingkey`, and the identity that goes with them).
    public static let signing = GitCredentialNeed(rawValue: 1 << 0)
    /// Contacts a remote: needs the Managed Git transport key pinned via `GIT_SSH_COMMAND`.
    public static let transport = GitCredentialNeed(rawValue: 1 << 1)
}

/// Decides, per `git` invocation, whether Nucleic's own Managed Git credentials must be spliced in.
///
/// This exists because credential provisioning used to be the *call site's* job, and coverage was
/// therefore partial: of the commit-creating host paths, eight spliced `commitConfig()` and three
/// `merge --no-edit` sites did not. Those three inherited the user's ambient gitconfig instead —
/// including, for a 1Password user, `gpg.ssh.program=op-ssh-sign` and their personal
/// `user.signingkey` — so a Nucleic-originated commit could land signed by the *host* key while its
/// siblings were signed by the managed key. (Observed in this repo: two keys signing commits on the
/// same branch.) Enforcing here, at the one chokepoint every host-side git call passes through,
/// makes a new call site correct by default rather than correct-if-remembered.
///
/// Deliberately **not** applied to read-only git. Resolving credentials reads the Keychain and
/// writes a temp key, which must not happen on the `rev-parse`/`status`/`diff` hot path.
public enum GitCredentialPolicy {
    /// Classify `args` (a full git argv, leading global options included) into what it needs.
    /// Unrecognized verbs classify as empty — read-only until proven otherwise, so a new plumbing
    /// command can't silently start writing temp keys.
    public static func classify(_ args: [String]) -> GitCredentialNeed {
        guard let verb = subcommand(of: args) else { return [] }
        switch verb {
        // Writes a commit or a tag object, either directly or by replaying/continuing one.
        case "commit", "merge", "rebase", "cherry-pick", "revert", "am", "commit-tree", "stash",
             "verify-commit", "verify-tag":
            return .signing
        // Annotated/signed tags sign; the read-only and delete forms don't, and `tag -l` is hot
        // enough (branch/tag listing on every reconcile) to be worth excluding.
        case "tag":
            let readOnly: Set<String> = ["-l", "--list", "-d", "--delete", "-v", "--contains",
                                         "--points-at", "--merged", "--no-merged"]
            return args.contains(where: readOnly.contains) ? [] : .signing
        case "clone", "fetch", "push", "ls-remote", "submodule":
            return .transport
        // Fetch plus a merge/rebase that can write a commit.
        case "pull":
            return [.transport, .signing]
        // Only `remote update` goes to the network; `remote -v`/`add`/`set-url` are local.
        case "remote":
            return args.contains("update") ? .transport : []
        default:
            return []
        }
    }

    /// Splice Managed Git credentials into `args`/`env` when this invocation needs them.
    ///
    /// Returns the arguments and environment to actually run with, plus a `cleanup` the caller MUST
    /// invoke once the command finishes (it shreds the temp key material). Returns its inputs
    /// unchanged, with a no-op cleanup, whenever nothing needs to change — so the caller can splice
    /// the result in unconditionally.
    ///
    /// No-ops in three cases, each deliberate:
    ///   • **The caller already provisioned.** A `GIT_CONFIG_COUNT` in `env` (from `provisionHost`)
    ///     or a `user.signingkey=` already in `args` (from `commitConfig`) means an explicit call
    ///     site is in charge. Those sites carry identity and `unsignedFallback` semantics that can't
    ///     be inferred from argv, so they stay authoritative and are left exactly as they are.
    ///   • **Read-only git.** Classified as needing nothing.
    ///   • **No Managed Git key configured.** `commitConfig`/`provisionHost` return empty in
    ///     `.none`/`.token` mode, which preserves today's behavior for a user who signs with their
    ///     own key outside Nucleic — this enforces "the managed key or nothing", not "never the
    ///     user's key" for people who never chose a managed key.
    public static func resolve(
        args: [String], env: [String: String]
    ) -> (args: [String], env: [String: String], cleanup: @Sendable () -> Void) {
        // An explicit call site wins: `-c` beats `GIT_CONFIG_*`, and re-provisioning would write a
        // second temp key for no gain. `commit.gpgsign=` counts as provisioned too — that's what
        // `commitConfig` emits when it has decided *not* to sign (no managed key under `.forceOff`,
        // or a managed key whose private half won't load), and re-running it would just re-derive
        // the same decision.
        let provisioned: Set<String> = ["user.signingkey=", "commit.gpgsign="]
        guard env["GIT_CONFIG_COUNT"] == nil,
              !args.contains(where: { arg in provisioned.contains(where: arg.hasPrefix) })
        else { return (args, env, {}) }

        let need = classify(args)
        guard !need.isEmpty else { return (args, env, {}) }

        var outArgs = args
        var outEnv = env
        var cleanups: [@Sendable () -> Void] = []

        if need.contains(.signing) {
            let (flags, signEnv, cleanup) = GitHubCredentialProvisioner.commitConfig()
            if flags.isEmpty && signEnv.isEmpty {
                cleanup()
            } else {
                // Global options must precede the subcommand, and these `-c` flags override both the
                // user's config files and any `GIT_CONFIG_*` below.
                outArgs = flags + outArgs
                outEnv.merge(signEnv) { _, new in new }
                cleanups.append(cleanup)
            }
        }

        if need.contains(.transport) {
            let (hostEnv, cleanup) = GitHubCredentialProvisioner.provisionHost()
            if hostEnv.isEmpty {
                cleanup()
            } else {
                outEnv.merge(hostEnv) { _, new in new }
                cleanups.append(cleanup)
            }
        }

        let all = cleanups
        return (outArgs, outEnv, { for c in all { c() } })
    }

    /// The subcommand in a git argv, skipping the global options that may precede it.
    ///
    /// `-c`/`-C` and the separated forms of `--git-dir`/`--work-tree`/`--namespace`/`--exec-path`
    /// consume the *next* argument, so a naive "first token without a dash" would mistake a config
    /// value or a path for the verb (`git -c core.pager=less log` → "core.pager=less").
    static func subcommand(of args: [String]) -> String? {
        /// Global options whose value is a separate argv entry.
        let takesValue: Set<String> = ["-c", "-C", "--git-dir", "--work-tree", "--namespace",
                                       "--exec-path", "--super-prefix", "--config-env"]
        var i = 0
        while i < args.count {
            let arg = args[i]
            guard arg.hasPrefix("-") else { return arg }
            // `--git-dir=<path>` carries its value inline; only the separated form eats the next arg.
            i += takesValue.contains(arg) ? 2 : 1
        }
        return nil
    }
}
