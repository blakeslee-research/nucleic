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
    ///
    /// The home directory is looked up once (`getpwuid` on every call showed up in main-thread
    /// hang samples, via `Project.isNucleicControlled` from the sidebar's project summaries) and
    /// the answer is dropped whenever the `HOME` environment value it was derived under changes —
    /// the same "inputs changed, forget the base" rule ``ProjectControlCache`` applies — so a
    /// caller that redirects `HOME` still gets the redirected base. See ``ControlBaseCache``.
    public static var controlBase: String {
        #if DEBUG
        // The test seam is answered before the cache is consulted, so a base cached before a test
        // process installed its redirect can never be served in its place. See ``ControlBaseCache``.
        if let redirected = ControlBaseCache.testRedirectedBase { return redirected }
        #endif
        return ControlBaseCache.shared.base
    }

    /// Remembers the control base so it isn't rebuilt from a home-directory lookup on every call.
    ///
    /// What `FileManager.homeDirectoryForCurrentUser` answers is a function of the process's `HOME`
    /// environment value (falling back to the password database when unset). `getenv` is a cheap
    /// read, so each call compares the current `HOME` with the one the cached base was built under
    /// and rebuilds only when it differs — the lookup itself runs once per distinct `HOME`.
    /// Both inputs are injectable so a test can count lookups and move `HOME`.
    final class ControlBaseCache: @unchecked Sendable {
        static let shared = ControlBaseCache()

        #if DEBUG
        /// Test seam (DEBUG builds only; absent from a release build): the control base a test
        /// wants instead of `<home>/.nucleic/control`. Task-local, so a test binds its own and
        /// parallel tests don't see each other's; it wins over ``testProcessDefault``. It is read
        /// by ``ProjectCloner/controlBase`` before the cache answers, and the cache itself is
        /// untouched (a `ControlBaseCache` a test builds, or `shared.base`, still derives from `HOME`).
        @TaskLocal static var testControlBase: String?

        private static let processDefaultLock = NSLock()
        nonisolated(unsafe) private static var processDefaultBase: String?

        /// The base every task in the test process sees when none binds ``testControlBase``: set
        /// once by the test bundle's process guards to a fresh temporary folder, so no test touches
        /// the user's real control base. `nil` (the initial state) means "derive from `HOME`".
        static var testProcessDefault: String? {
            get { processDefaultLock.withLock { processDefaultBase } }
            set { processDefaultLock.withLock { processDefaultBase = newValue } }
        }

        /// The seam's answer: the task-local binding, else the process default, else `nil`.
        static var testRedirectedBase: String? { testControlBase ?? testProcessDefault }
        #endif

        private let environmentHome: @Sendable () -> String?
        private let lookupHome: @Sendable () -> String
        private let lock = NSLock()
        private var cached: (environmentHome: String?, base: String)?

        init(
            environmentHome: @escaping @Sendable () -> String? = {
                getenv("HOME").map { String(cString: $0) }
            },
            lookupHome: @escaping @Sendable () -> String = {
                FileManager.default.homeDirectoryForCurrentUser.path
            }
        ) {
            self.environmentHome = environmentHome
            self.lookupHome = lookupHome
        }

        var base: String {
            let environment = environmentHome()
            let hit = lock.withLock { () -> String? in
                guard let cached, cached.environmentHome == environment else { return nil }
                return cached.base
            }
            if let hit { return hit }
            let home = lookupHome()
            let base = ((home as NSString).appendingPathComponent(".nucleic") as NSString)
                .appendingPathComponent("control")
            lock.withLock { cached = (environment, base) }
            return base
        }
    }

    /// Whether `path` lives at or under the Nucleic-Control base directory — i.e. this is a
    /// repo Nucleic manages, not a user-chosen location. Compared in canonical
    /// (symlink-resolved) form so `/Users/me` and `/System/Volumes/Data/Users/me` match.
    ///
    /// Answered from ``ProjectControlCache`` — canonicalising costs a filesystem walk per path,
    /// and this runs from view bodies on the main thread (`Project.isNucleicControlled`). A path
    /// is resolved once; the entry is invalidated when the control base moves, and by
    /// ``invalidateControlCache()`` for an in-place symlink retarget the path string can't show.
    public static func isControlled(_ path: String) -> Bool {
        ProjectControlCache.shared.isControlled(path, controlBase: controlBase)
    }

    /// Forget every cached answer, so the next ``isControlled(_:)`` re-reads the filesystem. For a
    /// caller that changed what a path resolves to without changing the path (a retargeted symlink).
    public static func invalidateControlCache() {
        ProjectControlCache.shared.invalidateAll()
    }

    /// The uncached answer — one filesystem canonicalisation of `path` and of the control base.
    /// For a destructive caller that must not act on a remembered answer.
    public static func isControlledUncached(_ path: String) -> Bool {
        ProjectControlCache.evaluate(
            path: path, controlBase: controlBase, resolve: ProjectControlCache.defaultResolver)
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
    ///
    /// Round 6h (review X, X-N1): a candidate is free only when NOTHING is at its name, a link of any kind included
    /// (dangling or not): `attributesOfItem` does not follow the last component (`lstat`), where `fileExists` followed a
    /// link, so a dangling link at `<parent>/<folder>` used to be picked and every later step then refused that name.
    public static func uniqueDestination(parent: String, folder: String) -> String {
        let fm = FileManager.default
        func isFree(_ path: String) -> Bool { (try? fm.attributesOfItem(atPath: path)) == nil }
        let base = (parent as NSString).appendingPathComponent(folder)
        if isFree(base) { return base }
        var n = 2
        while true {
            let candidate = (parent as NSString).appendingPathComponent("\(folder)-\(n)")
            if isFree(candidate) { return candidate }
            n += 1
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
        // Round 6d (delta review 8 F7; the call-site change round 6b specified): the URL is checked before any spawn
        // (`GitRemoteManager.validateURL`: no leading `-`, no control character), and `--end-of-options` stands before
        // the URL and the destination (parse-options, git 2.24.0 and later), so neither can be read as an option.
        // `--branch` takes its value, whatever it starts with.
        if let why = GitRemoteManager.validateURL(url) {
            throw GitError.commandFailed(command: "git clone", status: 128, stderr: why)
        }
        var args = ["clone"]
        if let branch { args += ["--branch", branch.value] }
        // A real network clone of a large repo can honestly outlive the default local-op bound. Round 6f (review RA, S1-1,
        // S3-1, S5-3): inside an agent-writable root the runner clones into its own staging folder in Nucleic's data folder
        // and moves the finished clone to `destination` afterwards. Round 6g (review RA, RA6f-1; H3-D124 revised): before
        // git runs, the runner RESERVES `destination` with an empty folder of its own, so a second set-up that picked the
        // same name (`uniqueDestination` sees the folder) is refused before its git runs
        // (`HostGitRefusal.location(.pointerMismatch, …)`, nothing recorded); the finished clone replaces that empty folder
        // by one plain rename. Something that filled or replaced it by then, a parent folder replaced while git ran, or a
        // clone that is not what git makes throws the runner's `HostGitRefusal.setupDestinationReplaced(.clone, …)` (M31),
        // and nothing of the clone is left at `destination`; a move that fails for another reason is a plain
        // `GitError.commandFailed`. A refused or failed clone leaves at `destination` nothing of its own (the empty folder
        // is removed while it is still the runner's), so a caller removes nothing after a throw. A destination on another
        // disk than the data folder throws `cloneAcrossVolumes` (M39) before git runs. Like every other refusal, nothing
        // here swallows them. `url` is a URL or an absolute path: a relative local source is refused there (it would be
        // read against the staging folder).
        try await git.checked(args + ["--end-of-options", url, destination], in: parent, env: env, timeout: 900)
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
    ///
    /// H3 landing 1b (the origin pin): the clone lives in the control base, where the app-owned profile carries no
    /// `remote.*` key of the repository, so `git remote set-url|remove` through the runner cannot see the clone's `origin`.
    /// The write is made by the replay's own installer instead (`HostGitProfile.applyReplay`: a copy of `<C>/config`
    /// installed under `config.lock` through a descriptor of the git directory whose identity is the one the resolver just
    /// took), on a repository the app made seconds before. The address is the source's pin when it has one (a source
    /// inside an agent-writable root shows the profile no `origin`), else its own `origin`; it is written without a password
    /// (the address the pin gets: a secret never goes into the clone's config through this path); an address with any other
    /// problem (a folder, a query, a non-plain character...) is not written at all: the clone keeps the `origin` that
    /// `git clone` gave it, and one log line says so. The removal case (the source has no `origin`) also unsets `branch.<checked-out>.remote|merge`
    /// that name `origin`, as `git remote remove` did; `refs/remotes/origin/*` stay (a stated difference).
    public func adoptUpstreamRemote(fromLocalSource source: String, into clone: String) async {
        // S6/FLOW-8: a source the pin governs shows the profile no remote, so a source with no pin has its `origin` read as DATA
        // (the profile builder's capture, the plain name `origin`; the clone's own `origin` is then repository data and
        // never a pin, and is not removed); any other source is asked by git as before.
        let sourceOrigin: String?
        if HostGitOriginPinRules.governs(root: source) {
            sourceOrigin = await HostGitReadRepository.repositoryRemotes(root: source, trust: HostGitTrust.current)
                .first(where: { $0.isNamedOrigin })?.dataAddress
        } else {
            sourceOrigin = (try? await git.checked(["remote", "get-url", "origin"], in: source))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let upstream = HostGitOriginPinRegistry.shared.pushPin(forRoot: source)?.fetchURL ?? sourceOrigin
        // Round 6d (delta review 8 F7; round 6b's specified change): `upstream` is read from the local source's own
        // config, which an agent may have written, so it is used only when `GitRemoteManager.validateURL` accepts it, and
        // after `--end-of-options` (`remote` subcommands use parse-options, git 2.24.0 and later). One it refuses is
        // treated as no upstream: the clone's `origin` (the local source path) is removed, as when the source has none.
        // Round 6i (review X, X-§7b): a thrown call (a refusal of the host-git rule, M51 among them) is one log line instead
        // of nothing; no user text (the convert's result stands: the clone is complete either way). The line names the
        // kind of error only (git's own words can name a path; the host-git log lines carry none).
        do {
            let trust = HostGitTrust.current
            guard case .success(let location) = HostGitLocationResolver.checkWorkTree(clone, trust: trust),
                  let identity = HostGitLocationResolver.identity(of: location)
            else {
                HostGitNotices.log("hostgit.convert.adopt-upstream failed=1 kind=location", dedupeKey: nil)
                return
            }
            // What is written: the address without any password or token-shaped user name (a secret is always taken out
            // first, whatever the form of the address), and only when it then has NO other problem (`writableAddress`).
            // An address with any other problem is written nowhere: the clone keeps the `origin` that `git clone` gave it,
            // and one log line (no address) says so.
            var written: String?
            if let upstream, !upstream.isEmpty, GitRemoteManager.validateURL(upstream) == nil {
                // (An address `validateURL` refuses, one that reads as an option, is no upstream, as since round 6d: the
                // clone's `origin` is removed below.)
                guard let clean = HostGitOriginPinRules.writableAddress(upstream) else {
                    HostGitNotices.log("hostgit.convert.adopt-upstream skipped=1 kind=address", dedupeKey: nil)
                    return
                }
                written = clean
            }
            var changes: [HostGitConfigChange] = []
            var removals: [String] = []
            if let written {
                changes.append(HostGitConfigChange(key: "remote.origin.url", values: [written]))
            } else {
                removals.append("remote.origin")
                if let branch = try? await git.checked(["rev-parse", "--abbrev-ref", "HEAD"], in: clone),
                   !branch.isEmpty, branch != "HEAD"
                {
                    changes.append(HostGitConfigChange(key: "branch.\(branch).remote", values: []))
                    changes.append(HostGitConfigChange(key: "branch.\(branch).merge", values: []))
                }
            }
            let installed = try await HostGitProfile.applyReplay(
                HostGitReplayPlan(renames: [], removals: removals, changes: changes), location: location, identity: identity,
                dataRoot: NucleicPaths.dataRoot, probe: await git.inertProbe(trust: trust))
            if !installed { HostGitNotices.log("hostgit.convert.adopt-upstream failed=1 kind=replay", dedupeKey: nil) }
        } catch {
            let kind = error is HostGitRefusal ? "refusal" : (error is GitError ? "git" : "other")
            HostGitNotices.log("hostgit.convert.adopt-upstream failed=1 kind=\(kind)", dedupeKey: nil)
        }
    }
}

/// Remembers whether a path lives under the Nucleic-Control base, so `ProjectCloner.isControlled`
/// — read from SwiftUI bodies via `Project.isNucleicControlled` — never touches the filesystem
/// after a path's first answer.
///
/// Keyed by the path string as given, and valued by the answer from its canonical (symlink-resolved)
/// form. The control base's own canonical form is resolved once per distinct base string; a change
/// of base (a different home directory) drops every entry. A project moving changes `rootPath`,
/// which is a new key, so a stale answer is never read for the new location. What a path string
/// can't show is a symlink retargeted in place: ``invalidateAll()`` covers that.
///
/// The resolver is injectable so a test can count filesystem touches.
public final class ProjectControlCache: @unchecked Sendable {
    public typealias Resolver = @Sendable (String) -> String

    /// The spelling both sides of the comparison are brought into, whether or not the path exists yet:
    /// the deepest ancestor that exists is resolved through every link (`realpath`) and the rest is
    /// appended unchanged. `GitWorktreeManager.canonical` is not enough here: Foundation's
    /// `resolvingSymlinksInPath` strips `/private` from `/private/var/…` only for a path that exists, and
    /// stops at the first missing component, so a not-yet-created repository below a base reached
    /// through a link kept the link's spelling while the base was resolved, and never matched it.
    /// A `..` in the part that does not exist cannot be resolved against a link, so such a path answers
    /// ``unresolvable`` (the empty string), which lies under no base.
    public static let defaultResolver: Resolver = { resolveDeepestExisting($0) }
    public static let shared = ProjectControlCache()

    /// What ``defaultResolver`` answers for a path it refuses (a `..` below the deepest existing
    /// ancestor); ``compare(canonical:base:)`` never counts it as under anything.
    static let unresolvable = ""

    static func resolveDeepestExisting(_ path: String) -> String {
        #if os(Windows)
        return GitWorktreeManager.canonical(path)
        #else
        // Cut at the byte `/`, and `.`/`..` recognised as whole byte components (round 6d, review 10 S2-2: a `Character`
        // cut kept `a/\u{301}b` as one component and missed the `..` the kernel sees in `../\u{301}q`).
        let absolute = path.utf8.first == HostPathBytes.slash ? path : FileManager.default.currentDirectoryPath + "/" + path
        var head = HostPathBytes.components(absolute, omittingEmpty: true).filter { !HostPathBytes.same($0, ".") }
        var remainder: [String] = []
        while true {
            let candidate = "/" + head.joined(separator: "/")
            if let resolved = realpath(candidate, nil) {
                defer { free(resolved) }
                let existing = String(cString: resolved)
                if remainder.contains(where: { HostPathBytes.same($0, "..") }) { return unresolvable }
                let tail = remainder.reversed().joined(separator: "/")
                if tail.isEmpty { return existing }
                return existing == "/" ? "/" + tail : existing + "/" + tail
            }
            guard let last = head.popLast() else { return unresolvable }
            remainder.append(last)
        }
        #endif
    }

    /// Entries are tiny, but a long-lived process that sees many transient paths shouldn't grow
    /// without bound. Hitting the cap clears the table; the next answers re-resolve.
    static let capacity = 4096

    private let lock = NSLock()
    private let resolve: Resolver
    private var base: (raw: String, canonical: String)?
    private var answers: [String: Bool] = [:]

    public init(resolver: @escaping Resolver = ProjectControlCache.defaultResolver) {
        self.resolve = resolver
    }

    /// Whether `path` is at or under `controlBase`, compared canonically. Resolves through the
    /// filesystem only on a miss.
    public func isControlled(_ path: String, controlBase: String) -> Bool {
        enum Lookup { case hit(Bool), missBase, missPath(String) }
        let lookup = lock.withLock { () -> Lookup in
            guard let base, base.raw == controlBase else { return .missBase }
            if let answer = answers[path] { return .hit(answer) }
            return .missPath(base.canonical)
        }
        let baseCanonical: String
        switch lookup {
        case .hit(let answer):
            return answer
        case .missPath(let canonical):
            baseCanonical = canonical
        case .missBase:
            baseCanonical = resolve(controlBase)
            lock.withLock {
                base = (controlBase, baseCanonical)
                answers.removeAll(keepingCapacity: true)
            }
        }
        let answer = Self.compare(canonical: resolve(path), base: baseCanonical)
        lock.withLock {
            // Only record against the base it was computed for: a concurrent base change has
            // already dropped the table.
            guard base?.raw == controlBase else { return }
            if answers.count >= Self.capacity { answers.removeAll(keepingCapacity: true) }
            answers[path] = answer
        }
        return answer
    }

    /// Forget every answer and the resolved base.
    public func invalidateAll() {
        lock.withLock {
            base = nil
            answers.removeAll()
        }
    }

    /// Forget one path's answer — its project moved or a link on it was retargeted.
    public func invalidate(path: String) {
        lock.withLock { _ = answers.removeValue(forKey: path) }
    }

    /// The number of remembered paths (test visibility).
    var count: Int { lock.withLock { answers.count } }

    /// One uncached evaluation, shared by the cache's miss path semantics.
    static func evaluate(path: String, controlBase: String, resolve: Resolver) -> Bool {
        compare(canonical: resolve(path), base: resolve(controlBase))
    }

    /// Whole path components: `base` itself or anything below it, never a sibling that merely starts
    /// with the base's name. A refused path (``unresolvable``) is under nothing, and nothing is under
    /// a refused base.
    private static func compare(canonical canon: String, base: String) -> Bool {
        guard canon != unresolvable, base != unresolvable else { return false }
        // Whole components compared by bytes (round 6d, review 10: `Character` cuts and `==` merged a component that
        // starts with a combining mark into the one before it, and two Unicode spellings into one).
        // Round 6j (review S, S6i-4): the bytes of each side's CONTAINMENT KEY (`HostPathBytes.containmentKey`: the APFS
        // fold, and `/System/Volumes/Data/<firmlinked entry>` read as `/<entry>`), cut at 0x2F only, so a path given under
        // the data volume's name, or in another case or Unicode form of the same folder, is compared as the folder it is
        // (`realpath` keeps the firmlink spelling it is given, facts2 D(M-e)). Still whole components, never a prefix.
        let path = HostPathBytes.components(bytes: HostPathBytes.containmentKey(canon).bytes, omittingEmpty: true)
        let top = HostPathBytes.components(bytes: HostPathBytes.containmentKey(base).bytes, omittingEmpty: true)
        return path.count >= top.count && path.starts(with: top)
    }
}
