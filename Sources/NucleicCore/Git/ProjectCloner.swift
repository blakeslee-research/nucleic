import Foundation

/// Clones a remote git repository onto disk and owns the "Nucleic Control" location —
/// `~/.nucleic/control/`, where Nucleic keeps repos it manages itself. A controlled repo
/// lives outside iCloud and outside the user's own folders, which (a) sidesteps the
/// sync-conflict / undownloaded-placeholder corruption that bites iCloud-hosted repos and
/// (b) signals the working copy is Nucleic's to manage, not a tree the user edits by hand.
///
/// Pure path math is `static` + unit-testable; the clone itself is an instance method over
/// `GitRunner`. Registration (saving the `Project`, deduping) lives in `AppStore`.
public struct ProjectCloner: Sendable {
    private let git: GitRunner

    public init(git: GitRunner = GitRunner()) {
        self.git = git
    }

    // MARK: - Control location (pure)

    /// Base directory for Nucleic-controlled repos: `~/.nucleic/control`.
    public static var controlBase: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ((home as NSString).appendingPathComponent(".nucleic") as NSString)
            .appendingPathComponent("control")
    }

    /// Whether `path` lives at or under the Nucleic-Control base directory — i.e. this is a
    /// repo Nucleic manages, not a user-chosen location. Compared in canonical
    /// (symlink-resolved) form so `/Users/me` and `/System/Volumes/Data/Users/me` match.
    public static func isControlled(_ path: String) -> Bool {
        let canon = GitWorktreeManager.canonical(path)
        let base = GitWorktreeManager.canonical(controlBase)
        return canon == base || canon.hasPrefix(base + "/")
    }

    /// Derive a repo folder name from a git URL — the last path component minus a trailing
    /// `.git`. Handles `https://…/org/repo.git`, scp-style `git@host:org/repo.git`, and
    /// trailing slashes. Falls back to `repo` when nothing usable remains.
    public static func repoFolderName(fromGitURL url: String) -> String {
        var s = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        if let cut = s.lastIndex(where: { $0 == "/" || $0 == ":" }) {
            s = String(s[s.index(after: cut)...])
        }
        if s.hasSuffix(".git") { s.removeLast(".git".count) }
        let sanitized = Slug.sanitize(s, fallback: "repo")
        return sanitized.isEmpty ? "repo" : sanitized
    }

    /// A collision-free `parent/<folder>` path: returns `parent/folder` if free, else
    /// `parent/folder-2`, `-3`, … until one doesn't exist. Used so a controlled clone never
    /// clobbers an existing controlled repo of the same name.
    public static func uniqueDestination(parent: String, folder: String) -> String {
        let fm = FileManager.default
        let base = (parent as NSString).appendingPathComponent(folder)
        if !fm.fileExists(atPath: base) { return base }
        var n = 2
        while true {
            let candidate = (parent as NSString).appendingPathComponent("\(folder)-\(n)")
            if !fm.fileExists(atPath: candidate) { return candidate }
            n += 1
        }
    }

    /// Leftover controlled repos sitting under the control base with no live registration —
    /// "remnants" a prior install cloned before its metadata DB was wiped/lost. Each returned
    /// path is a directory directly under `controlBase` that carries a `.git` entry (so it's a
    /// real checkout, not a stray file). Empty when the base doesn't exist. Used on a fresh
    /// install to auto-enable the container service so those repos can be adopted again rather
    /// than looking broken. Pure filesystem scan — no git invocation, safe to call on launch.
    public static func controlledRemnants() -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: controlBase) else { return [] }
        return names.compactMap { name in
            let path = (controlBase as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return nil }
            // A cloned repo has a `.git` (a dir for a normal clone, a file for a worktree/submodule).
            let git = (path as NSString).appendingPathComponent(".git")
            return fm.fileExists(atPath: git) ? path : nil
        }
    }

    // MARK: - Clone / inspect

    /// Clone `url` into `destination` (which must not already exist). Creates the parent
    /// directory tree first and runs `git clone` from there; `branch` checks out a specific
    /// branch instead of the remote's default. Non-interactive: a private repo without cached
    /// credentials fails cleanly (GIT_TERMINAL_PROMPT=0) rather than hanging on a username
    /// prompt.
    public func clone(from url: String, into destination: String, branch: GitRef? = nil) async throws {
        let fm = FileManager.default
        let parent = (destination as NSString).deletingLastPathComponent
        try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
        // Run with the app's configured Managed Git credential (e.g. a Nucleic-managed key) pinned via
        // `IdentitiesOnly`, so the host's ssh never falls back to — or prompts the keychain for — the
        // user's personal ~/.ssh keys. Applied to **every** remote, not just github.com: Managed Git
        // is the one git identity. GIT_SSH_COMMAND governs only ssh transport, so a local-path clone is
        // unaffected; a no-op when no Managed Git credential is configured.
        let (env, cleanup) = GitHubCredentialProvisioner.provisionHost()
        defer { cleanup() }
        var args = ["clone"]
        if let branch { args += ["--branch", branch.value] }
        // A real network clone of a large repo can honestly outlive the default local-op bound.
        try await git.checked(args + [url, destination], in: parent, env: env, timeout: 900)
    }

    /// Initialize a brand-new git repo at `destination` (which must already exist) on `branch`
    /// and seed an empty initial commit, so the repo has a base commit for `git worktree add`
    /// and autoship to branch from. Used when a *new* project is created on disk — a Nucleic
    /// Control project, or a local project with "Create git repo" checked — so it's a working
    /// repo immediately rather than only on its first session. This is the same setup
    /// `GitWorktreeManager.create` applies lazily to a directory that isn't yet a repo (which
    /// delegates here), just run eagerly at creation time.
    ///
    /// The seed commit is committed **as the Managed Git identity, signed with the Nucleic-managed
    /// key** when one is configured (`commitConfig` — name "Nucleic" by default, email left on the
    /// repo's own `user.email` unless overridden in Settings); otherwise it's authored with the host's
    /// configured git identity — falling back to a Nucleic placeholder for whichever of name/email the
    /// machine lacks so a machine with no global identity still succeeds — and left unsigned so a
    /// configured-but-unusable signing key can't block it either. A managed key that can't sign right
    /// now also leaves the commit unsigned rather than signing with the host's own key.
    public func initRepo(at destination: String, branch: GitRef = GitRef("main")) async throws {
        let b = branch.value
        let initResult = try await git.run(["init", "-b", b], in: destination)
        guard initResult.ok else {
            throw GitError.commandFailed(
                command: "git init -b \(b)", status: initResult.status, stderr: initResult.stderr)
        }

        // Sign + attribute the seed commit to the Managed Git identity when a managed key is set;
        // `.forceOff` keeps it unsigned otherwise so a broken ambient signing key can't block init.
        let config = GitHubCredentialConfig.current()
        let (managedFlags, managedEnv, managedCleanup) =
            GitHubCredentialProvisioner.commitConfig(config, unsignedFallback: .forceOff)
        defer { managedCleanup() }
        var commit = managedFlags + ["commit", "--allow-empty", "-m", "Initial commit"]
        // Guarantee the commit has both a name and an email even on a machine with no configured git
        // identity. `commitConfig` already supplies user.name for a managed key (and user.email only
        // when overridden in Settings); fill a Nucleic placeholder for whichever piece neither it nor
        // the repo config provides, so `git commit` never fails with "please tell me who you are".
        let nameProvided = config.commitIdentity != nil
        let emailProvided = config.commitIdentity.flatMap { $0.email } != nil
        if !nameProvided {
            let haveName = (try await git.run(["config", "user.name"], in: destination)).ok
            if !haveName { commit = ["-c", "user.name=\(ManagedGitIdentity.name)"] + commit }
        }
        if !emailProvided {
            let haveEmail = (try await git.run(["config", "user.email"], in: destination)).ok
            if !haveEmail { commit = ["-c", "user.email=\(ManagedGitIdentity.email)"] + commit }
        }
        let commitResult = try await git.run(commit, in: destination, env: managedEnv)
        guard commitResult.ok else {
            throw GitError.commandFailed(
                command: "git commit --allow-empty -m 'Initial commit'",
                status: commitResult.status, stderr: commitResult.stderr)
        }
    }

    /// The branch a fresh clone checked out (the remote's default branch), e.g. `main` or
    /// `master`. Falls back to `main` if it can't be determined (e.g. a detached HEAD).
    public func detectDefaultBranch(at path: String) async -> GitRef {
        let name = try? await git.checked(["rev-parse", "--abbrev-ref", "HEAD"], in: path)
        guard let name, !name.isEmpty, name != "HEAD" else { return GitRef("main") }
        return GitRef(name)
    }

    /// After cloning one local repo into another (the non-destructive "convert to control"
    /// path), point the clone's `origin` at the *source's* upstream rather than the local
    /// source path that `git clone <localPath>` records — so the managed copy fetches/pushes to
    /// the real remote, matching a clone made directly from the URL. Best-effort: if the source
    /// has no `origin` remote, the clone's `origin` (the local source path) is removed instead,
    /// so it isn't left pointing at a directory the user may later move or delete. The clone
    /// keeps all of the source's commits regardless — `git clone` already copied them.
    public func adoptUpstreamRemote(fromLocalSource source: String, into clone: String) async {
        let upstream = (try? await git.checked(["remote", "get-url", "origin"], in: source))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let upstream, !upstream.isEmpty {
            _ = try? await git.run(["remote", "set-url", "origin", upstream], in: clone)
        } else {
            _ = try? await git.run(["remote", "remove", "origin"], in: clone)
        }
    }
}
