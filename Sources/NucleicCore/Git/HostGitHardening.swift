import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The rule: how host git is started (sections 3.1, 3.3, 3.6, 3.7, 3.12.3).
enum HostGitHardening {
    static let networkProtocols = "https:ssh:http"
    /// The arguments the rule may insert before the caller's own (section 3.1). Round 6d's worst case, every bound at its
    /// cap: fixed pins 60 (a1 to a21 with a14's fixed part; a21 is round 6d's), a14's aliases 16 (8 helpers), hook
    /// switches 48, c1 2, c2 16 (8 helpers), d1 10 and d2 8 (d2 is 6 when the user has no key: H1-3), d3 8, row e 48
    /// (`maxReemittedEntries`, now enforced: R6-7), row g 32 (16 names), row f's reserve 128 (empty in landing 1), verb
    /// flags 6, landing 1b's a22 (the two Git LFS endpoint pins `lfs.url` and `lfs.pushurl`, 4) and a23 (the pin's
    /// promisor remote of a partial clone: `url`, `promisor` and `partialclonefilter`, 6): 392, a margin of 2.
    /// Row f's 128 are reserved, not used, so the largest prefix an app call can get today is 264.
    static let maxPrefixCount = 394
    /// Round 6d (delta review 6, R6-7): the caller's `GIT_CONFIG_COUNT` entries `prepare` re-emits as `-c` (row e) are at
    /// most this many; above it the call is refused (`verbRefusedInProfile`), so `maxPrefixCount`'s arithmetic holds.
    static let maxReemittedEntries = 24
    /// Round 6e (review A2, A2-6): the flag the runner inserts after `init` and `clone` inside an agent-writable root, and
    /// the first git that knows it. `--ref-format` and `GIT_DEFAULT_REF_FORMAT` appeared in 2.44.0 (`builtin/clone.c`,
    /// `builtin/init-db.c`, `setup.c` at v2.44.0; absent at v2.43.0); the reftable backend itself in 2.45.0;
    /// `init.defaultRefFormat` in 2.47.0.
    static let filesRefFormatFlag = "--ref-format=files"
    static let refFormatOptionIntroduced = HostGitVersion(major: 2, minor: 44, patch: 0)
    /// githooks(5) at v2.56.0 (section 3.4).
    static let hookEvents: [String] = [
        "applypatch-msg", "pre-applypatch", "post-applypatch", "pre-commit", "pre-merge-commit",
        "prepare-commit-msg", "commit-msg", "post-commit", "pre-rebase", "post-checkout", "post-merge",
        "pre-push", "pre-receive", "update", "proc-receive", "post-receive", "post-update",
        "reference-transaction", "push-to-checkout", "pre-auto-gc", "post-rewrite", "sendemail-validate",
        "fsmonitor-watchman", "post-index-change",
    ]

    /// Section 3.3.
    static func verbClass(of args: [String]) -> HostGitVerbClass {
        guard let verb = HostGitArgv.verb(of: args) else { return .hookFiring }
        let rest = HostGitArgv.rest(of: args)
        if ["clone", "fetch", "pull", "push", "ls-remote", "submodule"].contains(verb)
            || (verb == "remote" && HostGitArgv.firstPositional(rest) == "update") {
            return .network
        }
        guard isReadForm(verb: verb, rest: rest) else { return .hookFiring }
        // H3-D43: a read verb that runs a textconv, filter or external diff program is hook-firing. Round 6g (review
        // RB, RB6f-4; H3-D148): the options as git's parser takes them, abbreviations included (`cat-file --textc`).
        let before = HostGitArgv.beforeDoubleDash(rest)
        if before.contains(where: { argument in
            ["--textconv", "--filters", "--ext-diff"].contains { matchesLongOption(argument, $0) }
        }) {
            return .hookFiring
        }
        return .read
    }

    /// Round 6g (review RB, RB6f-4; H3-D148): whether `argument` is the long option `option` as git's option parser
    /// takes it: the option itself or an abbreviation of it of at least 3 bytes (`--t`), after cutting an attached
    /// `=value` at the first `=` byte. By bytes. Over-inclusive on purpose: an ambiguous prefix (git refuses it) or
    /// another option's full name that is also a prefix (`--text` for `--textconv`, `--filter=…` for `--filters`) counts
    /// too, which only makes more calls hook-firing (and so walk).
    private static func matchesLongOption(_ argument: String, _ option: String) -> Bool {
        guard ArgBytes.hasPrefix(argument, "--") else { return false }
        let name = ArgBytes.split(argument, atFirst: ArgBytes.equals).head
        return name.utf8.count >= 3 && ArgBytes.hasPrefix(option, name)
    }

    /// Section 3.3: `rev-parse` (in the forms below) and `worktree list` are inert queries. Not `version`, which never has
    /// a location and is `.noLocation`.
    ///
    /// Round 6e (review A2, finding D; applied by the wiring step): `config` and `remote` are NO LONGER inert. An inert
    /// query runs as plain git on the real location, and git follows `include.path`/`includeIf` in the repository's
    /// config, which an agent writes: with an include naming another repository's config, `remote get-url origin` and
    /// `config --get remote.origin.url` answered THAT repository's URL, credentials included (measured, 2.47.3, made-up
    /// values). Their read forms now run under the app-owned profile (`.appOwned`), whose rendered config never holds a
    /// repository's include (the builder lists a copy with `config --file`, which follows none, and never carries
    /// `include.*`/`includeIf.*`). A read with no repository is `.noLocation` as before (the app's own global file).
    /// Loss: remotes, branch settings and identity a repository defines only in a file its own config includes are no
    /// longer seen by the app (its profiled pushes never saw them).
    static let inertQueryVerbs: [String] = ["rev-parse", "worktree list"]

    /// Section 3.3: the only arguments with which `rev-parse` stays inert; any other makes it profiled.
    static let inertRevParseArguments: [String] = [
        "--git-dir", "--git-common-dir", "--absolute-git-dir", "--show-toplevel", "--show-prefix", "--show-cdup",
        "--show-object-format", "--git-path", "--is-inside-work-tree", "--is-inside-git-dir", "--is-bare-repository",
        "--is-shallow-repository", "--path-format", "--local-env-vars", "--shared-index-path",
    ]

    /// Row g of 3.6.1: the verbs that stage or check out; only they get the required markers.
    static let stagingVerbs: [String] = [
        "add", "commit", "stash", "checkout", "switch", "restore", "reset", "merge", "rebase", "cherry-pick", "revert",
        "am", "apply --index", "read-tree -u", "worktree add", "rm", "mv", "update-index --add",
    ]

    /// Round 6h (S8-12, parity with the package's h3-sdk-fix-9; the abbreviation rule of H3-D148): whether a call stages,
    /// checks out or otherwise writes index content through the repository's filters, so that it gets row g's markers
    /// and is refused while the profile's staging is unavailable (`HostGitReadLocation.stagingUnavailable`, M11b/M27).
    /// A superset of matching `stagingVerbs` exactly (the runner's former `HostGitArgs.matchesAny`, deleted in round 6i): every one of the 18 forms, its flag also as git's parser reads it (`apply --ind` is
    /// `--index`, `update-index --ad` is `--add`: `spellsLongOption`; `read-tree -mu` holds `-u`: `shortClusterHolds`),
    /// anywhere among the arguments; plus `stagingFormsBeyondTheSharedList` and `update-index` with a path
    /// (`updateIndexStagesAPath`). Over-inclusion only adds row g's checks and that refusal. Pure.
    static func isStagingCall(_ args: [String]) -> Bool {
        guard let verb = HostGitArgv.verb(of: args) else { return false }
        return isStagingForm(verb: verb, rest: HostGitArgv.rest(of: args))
    }

    /// Round 6h (S8-12): forms that write the index or the work tree through the filters which `stagingVerbs` does not
    /// name, in its format:
    /// - `apply -3` / `--3way`: implies `--index` unless `--cached` (git's documentation), so it writes the index and the
    ///   work tree; `-3` also counts inside a short cluster (`-R3`; `-p3`/`-C3` too: over-inclusive only). The app sends
    ///   `apply --3way` reading the patch on standard input (`AppStore.applyCarriedPatch`).
    /// - `apply --cached`: writes the index.
    /// - `checkout-index`: writes work-tree files through the smudge filter (every form).
    /// - `pull`: merges or rebases into the index and the work tree (every form).
    /// - `bisect` (round 6j, Y6i-7; the package's R9-6): `bisect start <bad> <good>`, `good`, `bad`, `skip` and `reset`
    ///   check out through the smudge filter (every form: `bisect run` is refused by the profile anyway).
    private static let stagingFormsBeyondTheSharedList = [
        "apply --3way", "apply -3", "apply --cached", "checkout-index", "pull", "bisect",
    ]

    /// `isStagingCall` for the verb and the arguments after it.
    private static func isStagingForm(verb: String, rest: [String]) -> Bool {
        func given(_ word: String) -> Bool {
            if ArgBytes.hasPrefix(word, "--") {
                return rest.contains { HostPathBytes.same($0, word) || spellsLongOption($0, word) }
            }
            if HostPathBytes.startsWithDash(word) {
                let bytes = Array(word.utf8)
                return rest.contains {
                    HostPathBytes.same($0, word) || (bytes.count == 2 && shortClusterHolds($0, bytes[1]))
                }
            }
            return rest.contains { HostPathBytes.same($0, word) }
        }
        for form in stagingVerbs + stagingFormsBeyondTheSharedList {
            let words = form.split(separator: " ").map(String.init)
            guard let first = words.first, HostPathBytes.same(first, verb) else { continue }
            if words.dropFirst().allSatisfy(given) { return true }
        }
        // Round 6i (review X §7c): `clean -x`/`-X` (in any short cluster: `-ffdX`) reads the exclude files, which the
        // profile's staging check covers; the app's own `clean -ffdX -- <paths>` (WorktreeManager) is such a call.
        if HostPathBytes.same(verb, "clean"),
           HostGitArgv.beforeDoubleDash(rest).contains(where: { shortClusterHolds($0, 0x78) || shortClusterHolds($0, 0x58) })
        {
            return true
        }
        return HostPathBytes.same(verb, "update-index") && updateIndexStagesAPath(rest)
    }

    /// Round 6h (S8-12; the package's `updateIndexStagesAPath`): whether an `update-index` call (arguments after the verb)
    /// hashes a work-tree file into the index, which runs the clean filter: any path operand (before or after `--`),
    /// `--stdin` (paths from standard input) or `--again`/`-g` (the paths whose entry differs from `HEAD`), as git
    /// abbreviates or clusters them. Not with `--force-remove` by its exact spelling (it only removes entries; the app's
    /// own `update-index --force-remove -- <paths>` in `WorktreeManager` and `NvrsionTrunk` stays as it was, so it is not
    /// refused while staging is unavailable; an abbreviation stays staging, the safe direction). An option's separate
    /// value (`--cacheinfo <mode> <object> <path>`, `--index-version <n>`) reads as a path: over-inclusive only.
    /// `--refresh` and `--really-refresh` without a path stay as they were (they compare; they store no object).
    ///
    /// Round 6i (review Y, Y6h-3): `--force-remove` is read IN ORDER, as git applies it: it holds for the paths after it,
    /// until an argument of at least 6 bytes that is a prefix of `--no-force-remove` clears it. A path, `--stdin`,
    /// `--again` or `-g` met while it does not hold is staging. Round 6h let any `--force-remove` anywhere make the whole
    /// call not staging (`update-index f --force-remove`, `--force-remove --no-force-remove f`).
    private static func updateIndexStagesAPath(_ rest: [String]) -> Bool {
        var forceRemove = false
        var optionsEnded = false
        let clearing = Array("--no-force-remove".utf8)
        for argument in rest {
            if optionsEnded {
                if !forceRemove { return true }
                continue
            }
            if HostPathBytes.same(argument, "--") {
                optionsEnded = true
                continue
            }
            if HostPathBytes.same(argument, "--force-remove") {
                forceRemove = true
                continue
            }
            let bytes = Array(argument.utf8)
            if bytes.count >= 6, clearing.starts(with: bytes) {
                forceRemove = false
                continue
            }
            if !HostPathBytes.startsWithDash(argument) || HostPathBytes.same(argument, "-") {
                if !forceRemove { return true }
                continue
            }
            if spellsLongOption(argument, "--stdin") || spellsLongOption(argument, "--again")
                || shortClusterHolds(argument, 0x67)   // `g`
            {
                if !forceRemove { return true }
            }
        }
        return false
    }

    /// Round 6h (Y6g-4, H3-D148's minimum; the package's `spellsLongOption`): whether git's option parser can read
    /// `argument` as the long option `option` (given with its `--`) with no attached value: the option itself, or an
    /// abbreviation of at least three bytes (`--` and one byte) that is a byte prefix of it, with no `=` byte. git 2.39 to
    /// 2.47 take any unique prefix (`--r` and `--re` are `--reason` for `worktree add` there; 2.48 and later refuse them as
    /// ambiguous). Over-inclusive on purpose: an ambiguous prefix counts too (git refuses the call itself).
    static func spellsLongOption(_ argument: String, _ option: String) -> Bool {
        let bytes = Array(argument.utf8)
        guard bytes.count >= 3, bytes[0] == 0x2D, bytes[1] == 0x2D, !bytes.contains(ArgBytes.equals) else { return false }
        return Array(option.utf8).starts(with: bytes)
    }

    /// Round 6h (the package's `shortClusterHolds`): a short option cluster (`-x`, `-mu`: one `-`, then at least one
    /// byte that is not `-`) holding the byte `letter`. Over-inclusive where a byte of the cluster is another option's
    /// attached value.
    private static func shortClusterHolds(_ argument: String, _ letter: UInt8) -> Bool {
        let bytes = Array(argument.utf8)
        guard bytes.count >= 2, bytes[0] == 0x2D, bytes[1] != 0x2D else { return false }
        return bytes.dropFirst().contains(letter)
    }

    /// Section 3.3: `.noLocation` when `hasLocation` is false; `.inertQuery` for the inert list (with `rev-parse` only in
    /// the forms above); `.appOwned` otherwise.
    static func profileKind(of args: [String], hasLocation: Bool) -> HostGitProfileKind {
        guard hasLocation else { return .noLocation }
        guard let verb = HostGitArgv.verb(of: args) else { return .appOwned }
        let rest = HostGitArgv.rest(of: args)
        guard inertQueryVerbs.contains(where: { HostGitArgv.matches(form: $0, verb: verb, rest: rest) }) else {
            return .appOwned
        }
        let inert: Bool
        switch verb {
        case "rev-parse": inert = revParseIsInert(rest)
        case "worktree": inert = true   // `worktree list`, matched above
        default: inert = false
        }
        return inert ? .inertQuery : .appOwned
    }

    /// Round 6e (finding D): whether `args` is a `config` READ of the repository's usual sources (one read action or a
    /// single key; no `--file`, `--blob` or `--edit`): the forms that were inert queries until this round. They now run
    /// under the profile, but they write nothing, so `HostGitArgs.isConfigWriting` must not take them for a write (no
    /// lock, no journal, no replay). Every other `config` form stays a write there, exactly as before.
    static func isConfigReadOfUsualSources(_ args: [String]) -> Bool {
        guard HostGitArgv.verb(of: args) == "config" else { return false }
        return configIsReadForm(HostGitArgv.rest(of: args), allowingOtherSources: false)
    }

    /// Section 3.7: whether the call's source is a bundle file, against the current trust snapshot. Review 1, MF1: only
    /// an ABSOLUTE source counts, whose last component is a regular file and not a link (`lstat`), and whose resolved path
    /// lies outside every agent-writable root. A relative source (a remote's name, `refs/heads/x`) is never a bundle,
    /// whatever the call's working directory holds, so `cwd` is not read.
    static func isBundleSource(args: [String], cwd: String) -> Bool {
        bundleSourceQualifies(args: args, trust: HostGitTrust.current)
    }

    /// `isBundleSource` against `trust` (the request's snapshot in `prepare`).
    private static func bundleSourceQualifies(args: [String], trust: HostGitTrustSnapshot) -> Bool {
        guard let verb = HostGitArgv.verb(of: args),
              ["fetch", "pull", "clone", "ls-remote"].contains(verb),
              let source = sourceArgument(verb: verb, rest: HostGitArgv.rest(of: args)),
              !source.isEmpty, !ArgBytes.contains(source, "://"), isAbsolutePath(source),
              // Round 6d (review 10): the lexical form by bytes; a source it cannot normalise is no bundle.
              let lexical = HostPathBytes.lexical(source)
        else { return false }
        #if os(Windows)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source, isDirectory: &isDirectory), !isDirectory.boolValue,
              (try? FileManager.default.destinationOfSymbolicLink(atPath: source)) == nil
        else { return false }
        let resolved = URL(fileURLWithPath: source).resolvingSymlinksInPath().path
        #else
        var info = stat()
        guard !HostPathBytes.containsNUL(source), lstat(source, &info) == 0,
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              let real = realpath(source, nil)
        else { return false }
        // `realpath`'s bytes; a result that is not UTF-8 is no bundle (a repaired string would name another file).
        let resolvedBytes = UnsafeBufferPointer(start: real, count: strlen(real)).map { UInt8(bitPattern: $0) }
        free(real)
        guard let resolved = HostPathBytes.validUTF8(resolvedBytes) else { return false }
        #endif
        return !trust.isInsideAgentWritableRoot(lexical) && !trust.isInsideAgentWritableRoot(resolved)
    }

    /// By bytes (round 6d, review 10): a `/` followed by a combining mark is one cluster, which `hasPrefix("/")` misses.
    private static func isAbsolutePath(_ path: String) -> Bool {
        #if os(Windows)
        let scalars = Array(path.unicodeScalars)
        if path.hasPrefix("\\\\") || path.hasPrefix("/") { return true }
        return scalars.count >= 3 && scalars[1] == ":" && (scalars[2] == "\\" || scalars[2] == "/")
        #else
        return path.utf8.first == HostPathBytes.slash
        #endif
    }

    /// Sections 3.6.1 to 3.6.4, 3.7 and 3.12.3. Starts no process. It reads the file system only for read-only lookups:
    /// the bundle test (`lstat` and `realpath` of an absolute fetch, pull, clone or ls-remote source),
    /// `HostGitExecutables.filteredSearchPath` (`realpath` of each PATH entry, for the child's PATH) and
    /// `HostGitExecutables.locate` (git's default signing programs and `ssh` on that PATH); for gh with a work tree it
    /// also makes sure the app's empty directory exists (`HostGitExecutables.emptyWorkingDirectory`, review 1, MF5).
    /// Also emits row g (from `request.readLocation?.requiredFilters`, staging verbs only), `GIT_OBJECT_DIRECTORY` for a
    /// located call and `GIT_NO_LAZY_FETCH=1` for an inert query. Refuses (`verbRefusedInProfile`, the argument a fixed
    /// table entry) a caller's global option other than `-c`, `-C`, `--git-dir` and `--work-tree`, a caller's config
    /// entry for a fixed, `alias.*`, `include.*`, `includeIf.*` or `hook.*` key (review 1, SF1), and a caller's option
    /// that would undo an inserted flag or override a pin (review 1, MF2).
    ///
    /// Round 6f: `GIT_NO_REPLACE_OBJECTS=1` for every located call of a repository that is not exempt (RB-3, H3-D129),
    /// locked over the caller's environment; a commit-making call (`HostGitCommitVerbs`, round 6g: the one list, RB6f-8)
    /// while the user-programs probe failed (`userPrograms.probeFailed`) is refused `.profileUnavailable(.unreadableConfig)`
    /// (S2-3, H3-D126); with the user's signing on and no key named, openpgp and x509 sign as the caller's or the user's
    /// own email, pinned as `user.signingKey` in gpg's exact-match form `<address>` (S2-5, H3-D127; round 6g, RB6f-1);
    /// options after `--`/`--end-of-options` are scanned for `pull`, `remote update`
    /// and `remote add` (git forwards them to `fetch` as options), and a `worktree add` whose branch name would start with
    /// `-` is refused (D-2; round 6h, Y6g-4: a name derived from the path, and one given with `-b`/`-B`, also inside a
    /// short-option cluster).
    ///
    /// Round 6h (H3-D168): every located call of a repository that is not exempt runs with `GIT_ADVICE=0` (AU-4), and such
    /// a call that is an inert query (the unprofiled reads and the runner's probes) with `GIT_TRACE2`, `GIT_TRACE2_EVENT`
    /// and `GIT_TRACE2_PERF` set to `0` (Y6g-5), all locked over the caller's environment (`baseEnvironment`). Round 6i
    /// (review Y §7 X2): a call with no location gets both locks too.
    static func prepare(_ request: HostGitSpawnRequest) -> Result<HostGitPreparedCommand, HostGitRefusal> {
        let args = request.arguments
        // Round 6d (review 10): the verb and its index from one reading (`HostGitArgv`, by bytes), so the verb placed in
        // the argv is always the argument at the index the rest is cut at.
        let verbIndex = HostGitArgv.verbIndex(of: args)
        let verb = verbIndex.map { args[$0] }
        let rest = HostGitArgv.rest(of: args)
        let exempt = request.keepsRepositoryPrograms
        let searchPath = HostGitExecutables.filteredSearchPath(
            request.inheritedEnvironment["PATH"], trust: request.trust)
        let repositoryHash = HostGitNotices.repositoryHash(commonDirectory: request.location?.commonDirectory ?? "")

        // The app-owned profile needs its `S` and a location (the runner refuses before building the request otherwise).
        if request.profileKind == .appOwned && (request.readLocation == nil || request.location == nil) {
            return .failure(.profileUnavailable(.buildFailed, repositoryHash: repositoryHash))
        }

        // Round 6f (S2-3, H3-D126): the user's settings could not be read, so nothing says whether or how the user signs,
        // or which helper and identity apply; a commit made now could differ from the user's own git. Refused with M11
        // (`unreadable-config`). Reads and the other calls go on with no user program, as before.
        // Round 6g (review RB, RB6f-8; H3-D148): the one list of commit-making verbs, shared with the runner's
        // `HostGitArgs.makesCommits`.
        if request.userPrograms.probeFailed, request.location != nil, let verb, HostGitCommitVerbs.contains(verb) {
            return .failure(.profileUnavailable(.unreadableConfig, repositoryHash: repositoryHash))
        }

        let isBundle: Bool = {
            guard let verb, ["fetch", "pull", "clone", "ls-remote"].contains(verb) else { return false }
            return bundleSourceQualifies(args: args, trust: request.trust)
        }()

        // The fixed rows, in the order of 3.6.1: a1 to a13, a14 (both parts), a15 to a20, b.
        var fixed = fixedPairs(throughRow: 13)
        fixed += aliasPairs(helpers: request.userPrograms.credentialHelpers)
        fixed += fixedPairs(fromRow: 15)
        // a22 (H3 landing 1b, the origin pin, C4 and D-6/D-7): the Git LFS endpoints of a pinned call, fixed so
        // neither the repository, `.lfsconfig` nor a caller's own `lfs.url` or `lfs.pushurl` (refused as fixed keys
        // below) chooses the server. They land among the leading `-c` arguments, which `HostGitLFS.pushCommand` forwards
        // to git-lfs unchanged. Only a non-exempt location's push and staging calls carry them (the runner decides).
        if let endpoints = request.originLFSEndpoints {
            fixed.append((key: "lfs.url", value: endpoints.url))
            fixed.append((key: "lfs.pushurl", value: endpoints.pushURL))
        }
        // a23 (S3): the one promisor remote the app supplies for a pinned partial clone. Its name is the app's own, its
        // `url` the pin's fetch address and its filter the repository's only when it is a valid filter spec; nothing of
        // the repository's own promisor remote reaches the profile. git hands these `-c` entries to the lazy fetch it
        // starts (`GIT_CONFIG_PARAMETERS`), so a missing object comes from the pin and from nowhere else.
        if let promisor = request.originPromisor {
            fixed.append((key: "remote.\(HostGitPromisorPin.remoteName).url", value: promisor.url))
            fixed.append((key: "remote.\(HostGitPromisorPin.remoteName).promisor", value: "true"))
            if let filter = promisor.filter {
                fixed.append((key: "remote.\(HostGitPromisorPin.remoteName).partialclonefilter", value: filter))
            }
        }
        if request.executable.hookPolicy == .pinEventSwitches {
            fixed += hookEvents.map { event -> Pair in (key: "hook.\(event).enabled", value: "false") }
        }
        // Round 4b, item 3, and review 1, SF1: a caller's own entry for a fixed key, a `-c` or a `GIT_CONFIG_COUNT`
        // entry, is refused (below), so the fixed pin is the last word. The variable rows (credential helpers, signing,
        // LFS) are the ones callers legitimately set; they come first, below the caller's entries.
        let fixedKeys = Set(fixed.map { normalizedKey($0.key) })
        // Round 6d (H1-2, H1-3, H1-4): the one signing answer porcelain and plumbing share. Round 6e (review A1, S1-1):
        // its `fallback` turns d2's switches off only when the commit would fail under the user's own settings and the
        // caller's (ssh with no key, or no signing program for the format); the repository's own entries never decide it.
        // git's default programs are looked up once, for d1 and for the answer alike (an exempt location gets no d rows
        // and no fallback, so nothing is looked up there).
        let signingDefaults = exempt
            ? SigningDefaultPrograms.notLookedUp : SigningDefaultPrograms.located(searchPath: searchPath, trust: request.trust)
        let signing = signingPlan(
            arguments: args, callerEnvironment: request.callerEnvironment, userPrograms: request.userPrograms,
            keepsRepositoryPrograms: exempt, defaultPrograms: signingDefaults)
        var variable: [Pair] = []
        if !exempt {
            variable.append((key: "credential.helper", value: ""))
            variable += request.userPrograms.credentialHelpers.map { helper -> Pair in (key: helper.key, value: helper.value) }
            variable += signingProgramPairs(request.userPrograms.signing, defaults: signingDefaults)
            variable += signingDataPairs(request.userPrograms.signing, unsignedFallback: signing.fallback)
            // Round 6f (S2-5, H3-D127): the key git would otherwise ask the signing program for is the committer
            // identity's, which the repository's own `user.email` (carried, agent-written) decides. Pinned to the
            // caller's or the user's own email instead; no user key exists here (d2 named none), so this is the only
            // `user.signingKey` among the rows. Round 6g (RB6f-1): the value is `<address>`, gpg's and gpgsm's
            // exact-match form (`signingPlan`).
            if let identity = signing.pinnedKeyIdentity {
                variable.append((key: "user.signingKey", value: identity))
            }
        }
        variable += lfsPairs(request.userPrograms, gitLFSPath: request.gitLFSPath)
        let pins = fixed + variable

        // Review 1, SF1: a caller's config entry for a key the rule fixes, or for `alias.*`, `include.*`, `includeIf.*`
        // or `hook.*`, is refused, whether it comes as a `GIT_CONFIG_COUNT` entry or (git only, below) as a leading `-c`.
        let callerEntries = configCountEntries(request.callerEnvironment)
        for entry in callerEntries {
            if let refused = refusedConfigKey(entry.key, fixedKeys: fixedKeys, fixed: fixed) {
                return .failure(.verbRefusedInProfile(argument: refused))
            }
        }

        // Row e: the caller's `GIT_CONFIG_COUNT` entries for keys pinned or reset above, in their order (a fixed key's
        // entry was refused above).
        // `user.signingKey` counts as pinned even when d2 leaves it out (round 6d, H1-3: no empty pin when the user has no
        // key), so a caller's counted key is placed exactly where it was before.
        var pinned = Set(pins.map { normalizedKey($0.key) })
        if !exempt { pinned.insert("user.signingkey") }
        let reemitted = callerEntries.filter { entry in
            let key = normalizedKey(entry.key)
            if fixedKeys.contains(where: { HostPathBytes.same($0, key) }) { return false }
            return pinned.contains(where: { HostPathBytes.same($0, key) }) || (!exempt && isCredentialHelperKey(key))
        }

        guard request.isGit else {
            // gh: the environment part only, with the pins as `GIT_CONFIG_COUNT` entries after the caller's own (3.1 step 7).
            var environment = baseEnvironment(request, verb: verb, isBundle: isBundle, searchPath: searchPath)
            let pinEntries = pins.map { pin -> (key: String, value: String) in (key: pin.key, value: pin.value ?? "true") }
            let entries: [(key: String, value: String)] = callerEntries + pinEntries + reemitted
            for (index, entry) in entries.enumerated() {
                environment["GIT_CONFIG_KEY_\(index)"] = entry.key
                environment["GIT_CONFIG_VALUE_\(index)"] = entry.value
            }
            environment["GIT_CONFIG_COUNT"] = String(entries.count)
            // Review 1, MF5: gh runs plain git by itself (`git status --porcelain` during `pr create` up to at least
            // v2.70.0), which gets the pins but none of the verb flags. Its work tree is the app's empty directory (the
            // runner starts gh in it too), so that git has no file and no submodule to walk; `GIT_DIR` and
            // `GIT_COMMON_DIR` still give it the remotes and the branches.
            if environment["GIT_WORK_TREE"] != nil {
                guard let empty = try? HostGitExecutables.emptyWorkingDirectory() else {
                    return .failure(.profileUnavailable(.buildFailed, repositoryHash: repositoryHash))
                }
                environment["GIT_WORK_TREE"] = empty
            }
            return .success(HostGitPreparedCommand(
                executablePath: request.executable.path, arguments: args, environment: environment))
        }

        // Round 6d (delta review 6, R6-7): row e is bounded, so `maxPrefixCount` holds whatever a caller counts (the
        // margin's arithmetic is at `maxReemittedEntries`). The app's own callers re-emit at most 6 (Managed Git's
        // signing set and one helper).
        guard reemitted.count <= maxReemittedEntries else {
            return .failure(.verbRefusedInProfile(argument: "GIT_CONFIG_COUNT"))
        }

        // Review 1, SF1: the caller's leading options are `-c <key>[=<value>]` pairs and the location options the resolver
        // reads (`-C`, `--git-dir`, `--work-tree`); any other global option, and a `-c` for a refused key, is refused.
        let leading = Array(args[..<(verbIndex ?? args.count)])
        if let refused = refusedLeadingOption(leading, fixedKeys: fixedKeys, fixed: fixed)
            ?? leadingLocationMismatch(leading, request: request)
        {
            return .failure(.verbRefusedInProfile(argument: refused))
        }
        // Review 1, MF2: git keeps the last occurrence of an option, so a caller's own option that undoes an inserted
        // flag or overrides a pin is refused (nothing after `--` or `--end-of-options` is an option).
        if let verb, let refused = refusedUndoingOption(verb: verb, rest: rest) {
            return .failure(.verbRefusedInProfile(argument: refused))
        }
        // H3 landing 1b (the origin pin rule): in a location that is not exempt the repository does not say where a
        // network call goes, so a call that names a remote, sets an upstream or runs `remote update` is refused here: a
        // call site that was missed fails with a refusal and never goes where the repository says.
        // "Where the repository does not say" = a location inside an agent-writable root and not exempt: the same question
        // the call sites ask (`AgentWritableFolders.contains`) and the profile builder's drop of the routing keys answers.
        if let location = request.location,
           HostGitOriginPinRules.governs(location: location, keepsRepositoryPrograms: exempt, trust: request.trust),
           let verb, let refused = originRefusal(verb: verb, rest: rest, isBundle: isBundle)
        {
            return .failure(.verbRefusedInProfile(argument: refused))
        }

        // Review 1, SF1: the variable rows (c1, c2, d1 to d3) and row e first, then the caller's leading options, then
        // every fixed pin (a1 to a20, a14 both parts, b), row f and row g, so nothing a caller passes beats a fixed one.
        var prefix = HostGitArgv.configArguments(variable)
        prefix += HostGitArgv.configArguments(reemitted.map { entry -> Pair in (key: entry.key, value: entry.value) })
        prefix += leading
        prefix += HostGitArgv.configArguments(fixed)
        prefix += request.extraPins   // row f: landing 2 only; empty in landing 1

        // Row g: the required filter markers, only for a profiled staging verb (H3-D75). Round 6h (S8-12): the forms of
        // `isStagingCall` (the list's forms as git abbreviates them, and the forms beyond it).
        if request.profileKind == .appOwned, let verb, isStagingForm(verb: verb, rest: rest) {
            let filters = request.readLocation?.requiredFilters ?? []
            guard filters.count <= 16 else {
                return .failure(.profileUnavailable(.tooManyFilters, repositoryHash: repositoryHash))
            }
            for name in filters {
                // A name that cannot be one `-c` key (an `=` or a line break) is not passed half-way. By bytes (round
                // 6d, review 10): an `=` followed by a combining mark is one cluster, which `contains("=")` misses, and git
                // would cut the key there.
                guard !name.isEmpty, !name.utf8.contains(where: { $0 == ArgBytes.equals || $0 == 0x0A || $0 == 0x0D || $0 == 0 })
                else { return .failure(.profileUnavailable(.unwritableEntry, repositoryHash: repositoryHash)) }
                prefix += ["-c", "filter.\(name).required=true"]
            }
        }

        var arguments = prefix
        if let verb, let index = verbIndex {
            arguments.append(verb)
            arguments += verbFlags(verb: verb, rest: rest, isBundle: isBundle)
            let afterSubcommand = subcommandFlags(verb: verb, rest: rest)
            if afterSubcommand.isEmpty {
                arguments += args[(index + 1)...]
            } else {
                // The sub-command, then its flags, then the rest: `stash --quiet apply` would be a `stash push`.
                arguments.append(args[index + 1])
                arguments += afterSubcommand
                arguments += args[(index + 2)...]
            }
        }
        // With no verb every argument is a leading option, already placed in `prefix`.

        let environment = baseEnvironment(request, verb: verb, isBundle: isBundle, searchPath: searchPath)
        return .success(HostGitPreparedCommand(
            executablePath: request.executable.path, arguments: arguments, environment: environment))
    }

    /// The fixed pins (rows a1 to a13, a15 to a21, and the fixed part of a14) as argv, for the parity test and the SDK
    /// copy's documentation.
    static func fixedPins() -> [String] {
        HostGitArgv.configArguments(fixedPairs(throughRow: 13) + fixedPairs(fromRow: 15))
    }

    // MARK: - Private: pins

    private typealias Pair = (key: String, value: String?)

    /// `core.hooksPath` (row a2): `/dev/null` on POSIX; on Windows an app-owned empty directory (H3-D10), named here
    /// without creating it (`HostGitExecutables.emptyWorkingDirectory` creates it).
    private static var hooksPath: String {
        #if os(Windows)
        return (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-hostgit-empty")
        #else
        return "/dev/null"
        #endif
    }

    /// Rows a1 to a13 and the fixed part of a14 (`throughRow: 13`), or a15 to a21 (`fromRow: 15`).
    private static func fixedPairs(throughRow last: Int) -> [Pair] {
        [
            (key: "core.fsmonitor", value: "false"),                                         // a1
            (key: "core.hooksPath", value: hooksPath),                                       // a2
            (key: "core.unsetEnvVars", value: "PERL5LIB"),                                   // a3
            (key: "diff.external", value: ""),                                               // a4
            (key: "core.pager", value: "cat"),                                               // a5
            (key: "core.editor", value: "true"), (key: "sequence.editor", value: "true"),    // a6
            (key: "core.askPass", value: ""),                                                // a7
            (key: "core.alternateRefsCommand", value: ""), (key: "core.gitProxy", value: ""),  // a8
            (key: "log.showSignature", value: "false"), (key: "merge.verifySignatures", value: "false"),  // a9
            (key: "submodule.recurse", value: "false"), (key: "fetch.recurseSubmodules", value: "false"),
            (key: "push.recurseSubmodules", value: "no"),                                    // a10
            (key: "gc.auto", value: "0"), (key: "maintenance.auto", value: "false"),         // a11
            (key: "http.saveCookies", value: "false"), (key: "http.cookieFile", value: ""),  // a12
            (key: "color.ui", value: "false"),                                               // a13
            (key: "alias.lfs", value: ""), (key: "alias.remote-https", value: ""),
            (key: "alias.remote-http", value: ""),                                           // a14, fixed part
        ]
    }

    private static func fixedPairs(fromRow first: Int) -> [Pair] {
        [
            (key: "diff.submodule", value: "short"),                                         // a15
            (key: "status.submoduleSummary", value: "false"),                                // a16
            (key: "diff.ignoreSubmodules", value: "dirty"),                                  // a17
            // a18 (review 4, SF1): above 1, git reads the index on several threads at offsets the file's own `IEOT`
            // extension gives, which the checked copy's single-threaded parse never looks at. `-c` beats every file and
            // `GIT_CONFIG_COUNT`; only `GIT_TEST_INDEX_THREADS` beats it, and the environment never carries that.
            (key: "index.threads", value: "1"),                                              // a18
            // a19 (round 4b, delta review 2 D6): a fetch that downloads a pack writes commit-graph files below
            // `objects/info/commit-graphs` (also through `pull` and `remote update`, whose child `fetch` reads the same
            // pin), and a link planted there sends them outside the repository. Git's default is `false`; the key is also
            // never carried into a profile, and `-c` beats every file and `GIT_CONFIG_COUNT`.
            (key: "fetch.writeCommitGraph", value: "false"),                                 // a19
            // a20 (round 5a, plan 3.14, H3-D66): with `core.splitIndex` on, git writes a shared index file
            // `<GIT_DIR>/sharedindex.<hash>` into the repository's own git directory even when `GIT_INDEX_FILE` names the
            // app's copy, and turns the copy into a split index, which the index guard refuses on the next call. Git's
            // default is `false`; the key is also never carried into a profile, and `-c` beats every file and
            // `GIT_CONFIG_COUNT`.
            (key: "core.splitIndex", value: "false"),                                        // a20
            // a21 (round 6d, delta review 6 R6-2): git records and replays conflict resolutions whenever `rr-cache/`
            // exists, even with `rerere.enabled` unset (`is_rerere_enabled`: -1 falls back to the folder's existence), and
            // writes `preimage`, `postimage` and `thisimage` by name below it, through a link the agent planted there. An
            // explicit `false` returns 0 before the folder is looked at (V on 2.47.3 with `rr-cache/` present and the
            // repository's own `rerere.enabled=true`: no record written, no recorded resolution replayed; R at v2.54.0).
            // Every `rerere.*` key is also never carried; `-c` beats every file and `GIT_CONFIG_COUNT`. The app never
            // removes `rr-cache`, so the user's own git keeps its records.
            (key: "rerere.enabled", value: "false"),                                         // a21
        ]
    }

    /// Row a14's variable part: `alias.credential-<n>=` for every user helper named by a bare name `<n>`.
    private static func aliasPairs(helpers: [HostGitKeyValue]) -> [Pair] {
        var seen = Set<String>()
        var result: [Pair] = []
        for helper in helpers {
            guard let value = helper.value, value.utf8.first != 0x21 else { continue }   // `!`: a shell command
            // git cuts the helper at the first space or tab byte (round 6d, review 10: by bytes, not clusters).
            let word = ArgBytes.firstWord(value, skippingLeading: true)
            // git runs `git credential-<word>` only for a word that is not a path; an alias name is letters, digits
            // and `-` (any other name could be no repository alias either).
            guard !word.isEmpty, !ArgBytes.contains(word, byte: 0x2F), !ArgBytes.contains(word, byte: 0x5C),
                  word.unicodeScalars.allSatisfy({ ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || $0 == "-" }),
                  seen.insert(word).inserted
            else { continue }
            result.append((key: "alias.credential-\(word)", value: ""))
        }
        return result
    }

    /// Row d1: the user's value, else git's default program on the filtered PATH (`defaults`, the same lookup the signing
    /// answer reads), else empty.
    private static func signingProgramPairs(_ signing: [HostGitKeyValue], defaults: SigningDefaultPrograms) -> [Pair] {
        let gpgProgram = lastValue(of: "gpg.program", in: signing)
        // `gpg.program` is git's older name for `gpg.openpgp.program`; the later pin would otherwise replace a user's
        // `gpg.program` with the default.
        let openpgpProgram = lastValue(of: "gpg.openpgp.program", in: signing) ?? gpgProgram
        return [
            (key: "gpg.program", value: gpgProgram ?? .some(defaults.gpg ?? "")),
            (key: "gpg.openpgp.program", value: openpgpProgram ?? .some(defaults.gpg ?? "")),
            (key: "gpg.x509.program", value: lastValue(of: "gpg.x509.program", in: signing) ?? .some(defaults.gpgsm ?? "")),
            (key: "gpg.ssh.program", value: lastValue(of: "gpg.ssh.program", in: signing) ?? .some(defaults.sshKeygen ?? "")),
            (key: "gpg.ssh.defaultKeyCommand", value: lastValue(of: "gpg.ssh.defaultkeycommand", in: signing) ?? .some("")),
        ]
    }

    /// Round 6e (review A1, S1-1): git's default signing programs as row d1 pins them where neither the caller nor the
    /// user names one: what `HostGitExecutables.locate` finds on the call's filtered PATH, nil where it finds nothing (d1
    /// then pins an empty value, which git cannot start). `prepare` and the runner's signing answer both take it from the
    /// call's inherited `PATH`, filtered the same way, so the pins and the answer agree.
    struct SigningDefaultPrograms: Sendable, Equatable {
        var gpg: String?
        var gpgsm: String?
        var sshKeygen: String?

        /// Nothing looked up (an exempt location: no d rows, no fallback).
        static let notLookedUp = SigningDefaultPrograms(gpg: nil, gpgsm: nil, sshKeygen: nil)

        /// The three programs on `searchPath` (read-only lookups: `stat` and `realpath`; no process).
        static func located(searchPath: [String], trust: HostGitTrustSnapshot) -> SigningDefaultPrograms {
            SigningDefaultPrograms(
                gpg: HostGitExecutables.locate("gpg", in: searchPath, trust: trust),
                gpgsm: HostGitExecutables.locate("gpgsm", in: searchPath, trust: trust),
                sshKeygen: HostGitExecutables.locate("ssh-keygen", in: searchPath, trust: trust))
        }

        /// For a call whose inherited environment is `inherited` (its `PATH` filtered as `prepare` filters it).
        static func located(inheritedEnvironment inherited: [String: String], trust: HostGitTrustSnapshot)
            -> SigningDefaultPrograms
        {
            located(searchPath: HostGitExecutables.filteredSearchPath(inherited["PATH"], trust: trust), trust: trust)
        }
    }

    /// Row d2: the user's value, else off. Round 6d:
    /// - (H1-3) no `user.signingKey` pin when the user's own files name none. An empty pin made git call the signing
    ///   program with an empty user id (`gpg -bsau ""`) instead of the committer identity's key. Leaving it out reads no
    ///   value of the repository's: `user.signingkey` is on `HostGitProfileKeys.neverCarried` and not on `carried`, so
    ///   `S/config` and `S/global` never hold the repository's value; an exempt location gets no d2 row at all.
    /// - (H1-2) `unsignedFallback`: `commit.gpgSign` and `tag.gpgSign` off for this call (see `signingPlan`).
    private static func signingDataPairs(_ signing: [HostGitKeyValue], unsignedFallback: Bool) -> [Pair] {
        let commitSign: String? = unsignedFallback ? "false" : (lastValue(of: "commit.gpgsign", in: signing) ?? .some("false"))
        let tagSign: String? = unsignedFallback ? "false" : (lastValue(of: "tag.gpgsign", in: signing) ?? .some("false"))
        var pairs: [Pair] = [
            (key: "commit.gpgSign", value: commitSign),
            (key: "tag.gpgSign", value: tagSign),
            (key: "gpg.format", value: lastValue(of: "gpg.format", in: signing) ?? .some("openpgp")),
        ]
        if let key = lastValue(of: "user.signingkey", in: signing) {
            pairs.append((key: "user.signingKey", value: key))
        }
        return pairs
    }

    // MARK: - Signing (round 6d: honest-use review H1-2, H1-3, H1-4)

    /// Whether a commit made with a call's configuration is signed, and with which key.
    enum SigningDecision: Sendable, Equatable {
        /// No signature. Plumbing passes `--no-gpg-sign` (or no flag).
        case unsigned
        /// Signed with `key`, the `user.signingKey` the call's own `-c` or `GIT_CONFIG_COUNT` entries, the user's own
        /// system and global files, or (an exempt location only, 3.6.6) the repository's own config name. Plumbing passes
        /// `-S`: the call's configuration names the same key (`--gpg-sign=<key>` is equivalent).
        case signed(key: String)
        /// Signed with no key named anywhere: git asks the signing program for the committer identity's key (openpgp,
        /// x509) or runs `gpg.ssh.defaultKeyCommand` (ssh; with none, git fails, for porcelain and plumbing alike).
        /// Plumbing passes `-S`.
        case signedWithDefaultKey
    }

    /// `signingDecision` and what the d2 row and the notice need.
    struct SigningPlan: Sendable, Equatable {
        let decision: SigningDecision
        /// The commit is unsigned because it would fail otherwise under the user's own settings and the caller's (round 6e,
        /// S1-1: ssh with no key and no `gpg.ssh.defaultKeyCommand`, or no signing program for the format): d2 pins
        /// `commit.gpgSign=false` and `tag.gpgSign=false` for the call.
        let fallback: Bool
        /// The `signingSkipped` notice's detail: with `fallback`, `unsigned` (the repository's own config names a key or
        /// a program of the format, which Nucleic does not use), else `no-key` or `no-program`; without it, `global-key`
        /// (signed with the user's own key where the repository names another), `pinned-identity` (round 6g, RB6f-1: the
        /// key pinned to the user's own address where the repository's own committer address is another; M45) or nil
        /// for no notice.
        let noticeDetail: String?
        /// Round 6f (S2-5, H3-D127): the email `prepare` pins as `user.signingKey` (row d2's place) because neither the
        /// caller nor the user names a key and the format is openpgp or x509: the caller's committer email, else the
        /// user's own `user.email`. Nil otherwise. The decision is then `.signed(key:)` with the same value. Round 6g
        /// (review RB, RB6f-1): in the exact-match form `<address>` (an identity already written so is kept).
        var pinnedKeyIdentity: String? = nil
    }

    /// The one answer to "is this commit signed, and with which key" for a call with `arguments` (the argv after the
    /// Managed Git splice, the caller's leading `-c` among them), `callerEnvironment` (its `GIT_CONFIG_COUNT` entries),
    /// the user's programs, the exemption of 3.6.6 and git's default signing programs on the call's PATH (`prepare`'s own
    /// lookup), computed from exactly what `prepare` pins (rows d1, d2, e and the caller's leading options). Porcelain
    /// commits get it through d2's switches; plumbing (`commit-tree`, which ignores `commit.gpgSign`) asks it and passes
    /// `-S` for both signed cases, no flag for `unsigned`, so the two can never disagree. Pure: reads nothing, starts
    /// nothing.
    static func signingDecision(
        arguments: [String], callerEnvironment: [String: String], userPrograms: HostGitUserPrograms,
        keepsRepositoryPrograms: Bool, defaultPrograms: SigningDefaultPrograms
    ) -> SigningDecision {
        signingPlan(
            arguments: arguments, callerEnvironment: callerEnvironment, userPrograms: userPrograms,
            keepsRepositoryPrograms: keepsRepositoryPrograms, defaultPrograms: defaultPrograms
        ).decision
    }

    /// Where a signing key's effective value comes from, in git's order under `prepare`'s argv: the caller's leading `-c`
    /// (after rows d and e), then its `GIT_CONFIG_COUNT` entries, then d1/d2 (the user's own files) or, for an exempt
    /// location, `S/config` (the repository's own, carried by 3.6.6) above `S/global` (the user's).
    private enum SigningSource: Equatable { case caller, user, repository, none }

    /// `signingDecision` with the fallback and the notice. Round 6e (review A1, S1-1): the repository's own config is
    /// agent-written, so its entries never decide whether a commit is signed (round 6d let a repository that merely NAMED
    /// `gpg.program`, `gpg.ssh.program`, `gpg.ssh.defaultKeyCommand`, `gpg.x509.program` or `user.signingKey` turn off the
    /// signatures of a user who signs with a global key, although the pins would have signed with that key):
    /// - signing off (`commit.gpgSign` not true): `unsigned`, no notice.
    /// - signing on from the user's own files (not exempt), and the commit would FAIL under the user's own settings and
    ///   the caller's alone: `unsigned` with `fallback` (d2's switches off). It fails when (a) the format is ssh and
    ///   neither the caller nor the user names a key or a `gpg.ssh.defaultKeyCommand` (git: "either user.signingkey or
    ///   gpg.ssh.defaultKeyCommand needs to be configured"), or (b) the format's program is named by neither (or named
    ///   empty) and git's default program (`gpg`, `gpgsm`, `ssh-keygen`) is not on the call's filtered PATH, so d1 pins an
    ///   empty program. The notice is `unsigned` when the repository (not exempt) names `user.signingKey` or a program
    ///   key of the format (the one use of its names: the wording), else `no-key` (a) or `no-program` (b).
    /// - a key named by the caller (Managed Git's key, or any explicit one) or the user: `signed(key:)`; notice
    ///   `global-key` when it is the user's and the repository names another.
    /// - round 6f (S2-5, H3-D127): signing on from the user's own files (not exempt), format openpgp or x509, no key named
    ///   by the caller or the user: `signed(key: <identity>)`, the identity pinned as `user.signingKey`
    ///   (`pinnedKeyIdentity`): the caller's committer email (`GIT_COMMITTER_EMAIL` in its environment, else its last
    ///   `committer.email`, then `user.email`, from its leading `-c`, then from its counted entries), else the user's own
    ///   `user.email` (system or global, a user file). Before, git asked the program for the committer identity's key,
    ///   and that identity was the repository's own `user.email`, which an agent writes: it chose which of the user's keys
    ///   signed the commit.
    ///   Round 6g (review RB, RB6f-1; H3-D127 revised): the pin is `<address>` (`exactAddressForm`), which gpg
    ///   (`-bsau "<a>"`) and gpgsm (`-u "<a>"`) match exactly against a key's email address; the bare address matched any
    ///   user id holding it as a substring (`me@x` also chose a key of `home@x`). ssh is never pinned: there
    ///   `user.signingKey` is a key file or a literal key, never an address, so ssh keeps the user's own key, the user's
    ///   `gpg.ssh.defaultKeyCommand` or the no-key fallback above. When the pin is the USER's own address (no caller
    ///   identity) and the repository's own committer address (`userPrograms.repositoryCommitterEmail`, its own two files
    ///   only; ASCII case and outer `<>` ignored) is another one, the notice detail is `pinned-identity` (M45): that
    ///   repository's commits were signed with its own address's key before, and now fail when the user has no key for
    ///   the global address. The repository's address only chooses whether the notice is given, never the key.
    /// - otherwise `signedWithDefaultKey` (openpgp and x509 ask the program for the committer identity's key; with no
    ///   identity from the caller or the user, that is still the repository's, a stated limit).
    /// Signing turned on by the caller is never turned off here: d2 sits below the caller's `-c`, so the fallback could
    /// not be enforced (no app caller turns it on without its own key). An exempt location reads its own config (git
    /// behaves as plain git there): no fallback. The repository's own signing entries never decide whether, or with which
    /// key, a commit is signed outside an exempt location (round 6f, S5-4): their names choose a notice's wording only;
    /// what remains of the repository's influence is its user-state includes (S2-4: the `conditional-include` notice)
    /// and, with no identity from the caller or the user, the default key above.
    static func signingPlan(
        arguments: [String], callerEnvironment: [String: String], userPrograms: HostGitUserPrograms,
        keepsRepositoryPrograms exempt: Bool, defaultPrograms: SigningDefaultPrograms
    ) -> SigningPlan {
        let leading = Array(arguments[..<(HostGitArgv.verbIndex(of: arguments) ?? arguments.count)])
        var leadingEntries: [HostGitKeyValue] = []
        var index = 0
        while index < leading.count {
            if leading[index] == "-c", index + 1 < leading.count {
                let (key, value) = ArgBytes.split(leading[index + 1], atFirst: ArgBytes.equals)
                leadingEntries.append(HostGitKeyValue(key: key, value: value))
                index += 2
            } else {
                index += 1
            }
        }
        let counted = configCountEntries(callerEnvironment).map { HostGitKeyValue(key: $0.key, value: $0.value) }
        func effective(_ key: String) -> (value: String??, source: SigningSource) {
            if let value = lastValue(of: key, in: leadingEntries) { return (value, .caller) }
            if let value = lastValue(of: key, in: counted) { return (value, .caller) }
            if exempt, let value = lastValue(of: key, in: userPrograms.repositorySigning.exemptEntries) {
                return (value, .repository)
            }
            if let value = lastValue(of: key, in: userPrograms.signing) { return (value, .user) }
            return (nil, .none)
        }
        let sign = effective("commit.gpgsign")
        guard isTrue(sign.value) else { return SigningPlan(decision: .unsigned, fallback: false, noticeDetail: nil) }

        let format = effective("gpg.format").value.flatMap { $0 }.map(ArgBytes.asciiLowercased) ?? "openpgp"
        let key = effective("user.signingkey")
        let keyValue = key.value.flatMap { $0 }.flatMap { $0.isEmpty ? nil : $0 }
        // The repository's own names (not exempt): used for the notice's wording only, never for the decision. Their
        // values are never read.
        let named: Set<String> = exempt ? Set<String>() : userPrograms.repositorySigning.names
        // The program keys of the format, in the order d1 pins them (the later pin wins in git), and git's default.
        let programKeys: [String]
        let defaultProgram: String?
        switch format {
        case "ssh":
            programKeys = ["gpg.ssh.program"]
            defaultProgram = defaultPrograms.sshKeygen
        case "x509":
            programKeys = ["gpg.x509.program"]
            defaultProgram = defaultPrograms.gpgsm
        default:
            programKeys = ["gpg.program", "gpg.openpgp.program"]
            defaultProgram = defaultPrograms.gpg
        }
        if !exempt && sign.source == .user {
            // The caller's value of any of `keys` (its leading `-c` after its counted entries, which row e places before
            // them), else the user's (d1's own order: the later key of `keys` first), else nil when neither names one.
            func callerOrUser(_ keys: [String]) -> String?? {
                if let value = lastValue(ofAny: keys, in: leadingEntries) { return value }
                if let value = lastValue(ofAny: keys, in: counted) { return value }
                for key in keys.reversed() {
                    if let value = lastValue(of: key, in: userPrograms.signing) { return value }
                }
                return nil
            }
            func usable(_ value: String??) -> Bool {
                guard let value, let text = value else { return false }
                return !text.isEmpty
            }
            let failure: String?
            if format == "ssh" && keyValue == nil && !usable(callerOrUser(["gpg.ssh.defaultkeycommand"])) {
                failure = "no-key"
            } else if let namedProgram = callerOrUser(programKeys) {
                failure = usable(namedProgram) ? nil : "no-program"
            } else {
                failure = (defaultProgram?.isEmpty ?? true) ? "no-program" : nil
            }
            if let failure {
                let repositoryKeys = ["user.signingkey"] + programKeys
                    + (format == "ssh" ? ["gpg.ssh.defaultkeycommand"] : [])
                let wording = repositoryKeys.contains { named.contains($0) } ? "unsigned" : failure
                return SigningPlan(decision: .unsigned, fallback: true, noticeDetail: wording)
            }
        }
        if let keyValue {
            let notice = key.source == .user && named.contains("user.signingkey") ? "global-key" : nil
            return SigningPlan(decision: .signed(key: keyValue), fallback: false, noticeDetail: notice)
        }
        // Round 6f (S2-5): no key named by the caller or the user (a key named EMPTY by the caller stays git's default:
        // the caller's own `-c` sits after the pin and would undo it, so nothing is pinned then).
        if !exempt && sign.source == .user && format != "ssh" && key.source != .caller {
            func nonEmpty(_ value: String??) -> String? {
                guard let value, let text = value, !text.isEmpty else { return nil }
                return text
            }
            let callerIdentity = callerEnvironment["GIT_COMMITTER_EMAIL"].flatMap { $0.isEmpty ? nil : $0 }
                ?? nonEmpty(lastValue(of: "committer.email", in: leadingEntries))
                ?? nonEmpty(lastValue(of: "committer.email", in: counted))
                ?? nonEmpty(lastValue(of: "user.email", in: leadingEntries))
                ?? nonEmpty(lastValue(of: "user.email", in: counted))
            if let identity = callerIdentity ?? userPrograms.userEmail.flatMap({ $0.isEmpty ? nil : $0 }) {
                // Round 6g (review RB, RB6f-1): the exact-match form, and M45 when the user's own address replaces the
                // repository's own committer address as the key's choice.
                let pinned = exactAddressForm(identity)
                let told = callerIdentity == nil && addressesDiffer(userPrograms.repositoryCommitterEmail, identity)
                return SigningPlan(
                    decision: .signed(key: pinned), fallback: false, noticeDetail: told ? "pinned-identity" : nil,
                    pinnedKeyIdentity: pinned)
            }
        }
        return SigningPlan(decision: .signedWithDefaultKey, fallback: false, noticeDetail: nil)
    }

    /// Round 6g (review RB, RB6f-1): `identity` in gpg's and gpgsm's exact-match form, `<address>`. Round 6h (review Y,
    /// Y6g-10): the address git itself would put into the commit's identity (`gitCleanedAddress`), so `" me@x. "` is
    /// `<me@x.>` (round 6i, Y-F4: git keeps the dot) and `<me@x>` stays `<me@x>`; an address that cleans to nothing is `<>` (no key matches it: the commit
    /// fails rather than sign with a key nobody chose). By bytes.
    private static func exactAddressForm(_ identity: String) -> String {
        "<" + String(decoding: gitCleanedAddress(identity), as: UTF8.self) + ">"
    }

    /// Round 6h (review Y, Y6g-10): `address` as git's `strbuf_addstr_without_crud` (ident.c) cleans an identity's email
    /// before it uses it: "crud" bytes (≤ 0x20, `.`, `,`, `:`, `;`, `<`, `>`, `"`, `\`, `'`) dropped at both ends, then
    /// every `<`, `>` and line feed inside dropped. By bytes; every byte dropped is ASCII, so the rest stays valid UTF-8.
    /// Round 6i (fact Y-F4, measured by integration 6c on git 2.54): the crud set is git's `crud()`: a byte ≤ 0x20 or one
    /// of `,` `:` `;` `<` `>` `"` `\` `'`. `.` is NOT crud: git keeps a trailing dot (`me@x. ` is `<me@x.>`), so the pin
    /// names the commit's own address.
    private static func gitCleanedAddress(_ address: String) -> [UInt8] {
        let crudMarks: [UInt8] = [0x2C, 0x3A, 0x3B, 0x3C, 0x3E, 0x22, 0x5C, 0x27]
        func crud(_ byte: UInt8) -> Bool {
            byte <= 0x20 || crudMarks.contains(byte)
        }
        var bytes = Array(address.utf8)[...]
        while let first = bytes.first, crud(first) { bytes = bytes.dropFirst() }
        while let last = bytes.last, crud(last) { bytes = bytes.dropLast() }
        return bytes.filter { $0 != 0x3C && $0 != 0x3E && $0 != 0x0A }
    }

    /// Round 6g (review RB, RB6f-1): whether the repository's own committer address `repository` names another address
    /// than `pinned`: ASCII case folded, one pair of outer `<>` dropped, then compared by bytes. A nil or empty repository
    /// address is never another one. Round 6h (Y6g-10): both cleaned as git cleans them first (`gitCleanedAddress`; that
    /// also drops the pin's own `<>`), so `"work@x "` is the same address as `<work@x>`.
    private static func addressesDiffer(_ repository: String?, _ pinned: String) -> Bool {
        func bare(_ address: String) -> [UInt8] {
            gitCleanedAddress(address).map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }
        }
        guard let repository else { return false }
        let own = bare(repository)
        return !own.isEmpty && own != bare(pinned)
    }

    /// git's boolean (`git_config_bool`): a valueless entry, `true`, `yes`, `on` (ASCII case) or a non-zero integer is
    /// true; anything else, and unset, is not.
    private static func isTrue(_ value: String??) -> Bool {
        guard let value else { return false }
        guard let text = value else { return true }
        let folded = ArgBytes.asciiLowercased(text)
        if ["true", "yes", "on"].contains(where: { HostPathBytes.same($0, folded) }) { return true }
        if let number = Int(folded) { return number != 0 }
        return false
    }

    /// Row d3 (and H3-D41's rewrite of a leading bare `git-lfs`).
    private static func lfsPairs(_ programs: HostGitUserPrograms, gitLFSPath: String?) -> [Pair] {
        let names = ["clean", "smudge", "process", "required"]
        if !programs.lfsFilter.isEmpty {
            // git runs `clean` and `smudge` only while `process` is unset, and this row always sets `process` (left out, the
            // repository's own would replace the user's filter). A git-lfs set-up from before the process filter (clean or
            // smudge, no process) therefore gets git-lfs's own process filter, which does the same work; any other filter
            // without `process` gets an empty one and does not run.
            // By bytes (round 6d, review 10): the first word, and a path's last component cut at the byte `/`.
            func runsGitLFS(_ command: String?) -> Bool {
                guard let command else { return false }
                let word = ArgBytes.firstWord(command)
                if HostPathBytes.same(word, "git-lfs") { return true }
                return word.utf8.first == HostPathBytes.slash && HostPathBytes.same(HostPathBytes.lastComponent(word), "git-lfs")
            }
            var gitLFSProcess: String?
            if lastValue(of: "filter.lfs.process", in: programs.lfsFilter) == nil, let gitLFSPath {
                let commands = ["clean", "smudge"].compactMap { lastValue(of: "filter.lfs.\($0)", in: programs.lfsFilter) }
                if !commands.isEmpty && commands.allSatisfy(runsGitLFS) {
                    gitLFSProcess = shellQuoted(gitLFSPath) + " filter-process"
                }
            }
            return names.map { name -> Pair in
                let key = "filter.lfs.\(name)"
                guard let entry = lastValue(of: key, in: programs.lfsFilter) else {
                    if name == "process", let gitLFSProcess { return (key: key, value: gitLFSProcess) }
                    return (key: key, value: name == "required" ? "false" : "")
                }
                guard let value = entry, name != "required", let gitLFSPath else { return (key: key, value: entry) }
                return (key: key, value: rewritingBareGitLFS(value, path: gitLFSPath))
            }
        }
        if programs.repositoryDefinesLFS, let gitLFSPath {
            let lfs = shellQuoted(gitLFSPath)
            return [
                (key: "filter.lfs.clean", value: "\(lfs) clean -- %f"),
                (key: "filter.lfs.smudge", value: "\(lfs) smudge -- %f"),
                (key: "filter.lfs.process", value: "\(lfs) filter-process"),
                (key: "filter.lfs.required", value: "true"),
            ]
        }
        return [
            (key: "filter.lfs.clean", value: ""), (key: "filter.lfs.smudge", value: ""),
            (key: "filter.lfs.process", value: ""), (key: "filter.lfs.required", value: "false"),
        ]
    }

    /// By bytes (round 6d): `git-lfs` followed by nothing, a space or a tab byte.
    private static func rewritingBareGitLFS(_ value: String, path: String) -> String {
        guard let after = ArgBytes.dropping("git-lfs", from: value) else { return value }
        guard after.isEmpty || after.utf8.first == 0x20 || after.utf8.first == 0x09 else { return value }
        return shellQuoted(path) + after
    }

    /// The last entry for `key` (compared case-insensitively in section and name); `.some(nil)` is a valueless entry.
    private static func lastValue(of key: String, in entries: [HostGitKeyValue]) -> String?? {
        let wanted = normalizedKey(key)
        guard let entry = entries.last(where: { HostPathBytes.same(normalizedKey($0.key), wanted) }) else { return nil }
        return .some(entry.value)
    }

    /// The last entry whose key is any of `keys` (round 6e: the openpgp program has two keys, and the caller's later one
    /// wins); `.some(nil)` is a valueless entry.
    private static func lastValue(ofAny keys: [String], in entries: [HostGitKeyValue]) -> String?? {
        let wanted = keys.map(normalizedKey)
        guard let entry = entries.last(where: { entry in
            let key = normalizedKey(entry.key)
            return wanted.contains { HostPathBytes.same($0, key) }
        }) else { return nil }
        return .some(entry.value)
    }

    /// Section and name lowercased; a subsection is case-sensitive and kept. Round 6d (review 10): cut at the first and
    /// the last `.` BYTE and folded with ASCII lower case, as git's `git_config_parse_key` does (a `.` preceded by a
    /// prepended code point, or a section in another script, would otherwise be read differently from git).
    private static func normalizedKey(_ key: String) -> String {
        let bytes = Array(key.utf8)
        guard let first = bytes.firstIndex(of: ArgBytes.dot), let last = bytes.lastIndex(of: ArgBytes.dot), first != last
        else { return ArgBytes.asciiLowercased(key) }
        let section = ArgBytes.asciiLowercased(String(decoding: bytes[..<first], as: UTF8.self))
        let subsection = String(decoding: bytes[first...last], as: UTF8.self)
        let name = ArgBytes.asciiLowercased(String(decoding: bytes[(last + 1)...], as: UTF8.self))
        return section + subsection + name
    }

    /// `credential.helper` or `credential.<url>.helper`, which row c1 resets (by bytes, round 6d).
    private static func isCredentialHelperKey(_ normalized: String) -> Bool {
        ArgBytes.hasPrefix(normalized, "credential.") && ArgBytes.hasSuffix(normalized, ".helper")
    }

    /// The caller's `GIT_CONFIG_COUNT` entries, in order; an entry without a value variable is skipped.
    private static func configCountEntries(_ environment: [String: String]) -> [(key: String, value: String)] {
        guard let text = environment["GIT_CONFIG_COUNT"], let count = Int(text), count > 0 else { return [] }
        return (0..<min(count, 1024)).compactMap { index -> (key: String, value: String)? in
            guard let key = environment["GIT_CONFIG_KEY_\(index)"],
                  let value = environment["GIT_CONFIG_VALUE_\(index)"]
            else { return nil }
            return (key: key, value: value)
        }
    }

    // MARK: - Private: the caller's options (review 1, SF1 and MF2)

    /// The refusal for a caller's config entry (`-c` or `GIT_CONFIG_COUNT`) whose key is fixed, or in `alias.*`,
    /// `include.*`, `includeIf.*` or `hook.*`; nil when the key may be set. The result is a fixed text or a key of
    /// `fixed`, never the caller's spelling (H3-D119).
    private static func refusedConfigKey(_ key: String, fixedKeys: Set<String>, fixed: [Pair]) -> String? {
        let normalized = normalizedKey(key)
        // The section: the bytes before the first `.` (round 6d, review 10), compared byte for byte.
        let section = ArgBytes.split(normalized, atFirst: ArgBytes.dot).head
        // A section or name with a byte outside ASCII is refused: git itself refuses such a key, so no honest caller
        // passes one, and the old Unicode lower-casing refused some of them as fixed keys (U+212A as `k`), which the
        // byte comparison below no longer does.
        let bytes = Array(normalized.utf8)
        let nameStart = (bytes.lastIndex(of: ArgBytes.dot).map { $0 + 1 }) ?? bytes.endIndex
        if section.utf8.contains(where: { $0 >= 0x80 }) || bytes[nameStart...].contains(where: { $0 >= 0x80 }) {
            return "-c invalid key"
        }
        // H3 landing 1b (C3): a `remote.*` entry (a `remote.<URL>.pushurl` for the very address a pinned call names, F10;
        // `remote.pushDefault`) is refused for every location: no app caller passes one.
        for (name, refusal) in [("alias", "-c alias"), ("include", "-c include"), ("includeif", "-c includeIf"),
                                ("hook", "-c hook"), ("remote", "-c remote")] where HostPathBytes.same(section, name) {
            return refusal
        }
        guard fixedKeys.contains(where: { HostPathBytes.same($0, normalized) }) else { return nil }
        return fixed.first { HostPathBytes.same(normalizedKey($0.key), normalized) }.map { "-c " + $0.key }
            ?? "-c pinned setting"
    }

    /// The global options the location resolver reads (they say where git runs, and the resolver checked that place).
    private static let locationOptions: Set<String> = ["-C", "--git-dir", "--work-tree"]

    /// Git's global options other than `-c` and the location options, for a fixed refusal text.
    private static let refusedGlobalOptions: [String] = [
        "--exec-path", "--namespace", "--config-env", "--super-prefix", "--attr-source", "--bare", "--paginate", "-p",
        "--no-pager", "-P", "--literal-pathspecs", "--glob-pathspecs", "--noglob-pathspecs", "--icase-pathspecs",
        "--no-replace-objects", "--no-lazy-fetch", "--no-optional-locks", "--no-advice", "--html-path", "--man-path",
        "--info-path", "--list-cmds", "--version", "--help",
    ]

    /// The first refused option among the caller's leading arguments (everything before the verb): only
    /// `-c <key>[=<value>]` for a key `refusedConfigKey` allows, `-C <dir>`, `--git-dir[=]<dir>` and `--work-tree[=]<dir>`
    /// pass.
    private static func refusedLeadingOption(_ leading: [String], fixedKeys: Set<String>, fixed: [Pair]) -> String? {
        var index = 0
        while index < leading.count {
            let argument = leading[index]
            if argument == "-c" {
                guard index + 1 < leading.count else { return "-c" }
                // git cuts `<key>=<value>` at the first `=` byte (round 6d, review 10).
                let key = ArgBytes.split(leading[index + 1], atFirst: ArgBytes.equals).head
                if let refused = refusedConfigKey(key, fixedKeys: fixedKeys, fixed: fixed) { return refused }
                index += 2
            } else if locationOptions.contains(argument) {
                guard index + 1 < leading.count else { return argument }
                index += 2
            } else if ArgBytes.hasPrefix(argument, "--git-dir=") || ArgBytes.hasPrefix(argument, "--work-tree=") {
                index += 1
            } else {
                let name = ArgBytes.split(argument, atFirst: ArgBytes.equals).head
                return refusedGlobalOptions.first { HostPathBytes.same($0, name) } ?? "global option"
            }
        }
        return nil
    }

    /// `--git-dir` or `--work-tree` among the caller's leading options when the directory it names (joined with the call's
    /// working directory after every `-C`, as git joins it) is not the request's location; nil when they agree or neither
    /// is given. git puts a `--git-dir` above the locked `GIT_DIR`, so this keeps git where the resolver checked (review 1,
    /// SF1, the supervisor's condition). Round 6d (review 10, S2-2): the comparison is made on the bytes git is given.
    /// The value is joined to the directory by concatenation, never normalised (git hands the kernel `<cwd>/<value>`, and
    /// the kernel resolves a `..` after a link, or after a name a cluster cut would have merged, physically), then
    /// resolved with `realpath`; only a path that does not resolve is compared lexically, by bytes (`HostPathBytes.lexical`;
    /// nil there is a mismatch). The result is compared byte for byte. Round 6e (review A1, S3-7): git applies each `-C`
    /// at once (`chdir`) but keeps `--git-dir` and `--work-tree` as they were written (`setenv`) and resolves them only at
    /// setup, against the directory every `-C` led to, whatever their order (2.47.3: `--git-dir=.git -C sub` is
    /// `sub/.git`, as is `-C sub --git-dir=.git`); so the last value of each is joined after the loop with the final
    /// directory. Before, a `--git-dir` given before a later `-C` was joined too early (a false refusal, not a bypass).
    private static func leadingLocationMismatch(_ leading: [String], request: HostGitSpawnRequest) -> String? {
        var directory = request.cwd
        var gitDirectoryValue: String?
        var workTreeValue: String?
        var index = 0
        while index < leading.count {
            let argument = leading[index]
            let value = index + 1 < leading.count ? leading[index + 1] : nil
            switch argument {
            case "-C":
                if let value, !value.isEmpty { directory = joined(directory, value) }
                index += 2
            case "--git-dir":
                if let value { gitDirectoryValue = value }
                index += 2
            case "--work-tree":
                if let value { workTreeValue = value }
                index += 2
            case "-c":
                index += 2
            default:
                if let named = ArgBytes.dropping("--git-dir=", from: argument) {
                    gitDirectoryValue = named
                } else if let named = ArgBytes.dropping("--work-tree=", from: argument) {
                    workTreeValue = named
                }
                index += 1
            }
        }
        let gitDirectory = gitDirectoryValue.map { joined(directory, $0) }
        let workTree = workTreeValue.map { joined(directory, $0) }
        if let gitDirectory {
            guard let location = request.location, samePlace(gitDirectory, location.gitDirectory) else { return "--git-dir" }
        }
        if let workTree {
            guard let tree = request.location?.workTree, samePlace(workTree, tree) else { return "--work-tree" }
        }
        return nil
    }

    /// `path` as git hands it to the kernel from `base`: itself when absolute, else `<base>/<path>`, never normalised.
    private static func joined(_ base: String, _ path: String) -> String {
        if isAbsolutePath(path) { return path }
        return ArgBytes.hasSuffix(base, "/") ? base + path : base + "/" + path
    }

    /// The same directory: byte-equal after `realpath` where both resolve; a side that does not resolve is taken
    /// lexically by bytes (`HostPathBytes.lexical`). A side with no answer (a NUL, a `..` above `/`, a resolved path that is
    /// not UTF-8) is never the same.
    private static func samePlace(_ first: String, _ second: String) -> Bool {
        func resolved(_ path: String) -> String? {
            #if os(Windows)
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            #else
            let found = HostPathBytes.withKernelPath(path) { (kernel: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>? in
                realpath(kernel, nil)
            }
            guard let real = found ?? nil else { return HostPathBytes.lexical(path) }
            defer { free(real) }
            return HostPathBytes.validUTF8(UnsafeBufferPointer(start: real, count: strlen(real)).map { UInt8(bitPattern: $0) })
            #endif
        }
        guard let left = resolved(first), let right = resolved(second) else { return false }
        return HostPathBytes.same(left, right)
    }

    /// What a caller's option does to an inserted flag or a pin.
    private enum Undo {
        /// Never (the form is the inserted flag itself, or harmless).
        case never
        /// Always, whatever its value.
        case always
        /// Unless its attached value is one of these; `valueless` says whether the form without a value is harmless.
        case unlessValue(Set<String>, valueless: Bool)
        /// Only when its attached value is one of these.
        case onlyValue(Set<String>)
    }

    /// One long option a caller may not use to undo what the rule inserts or pins. `name` has no dashes; `negated` is what
    /// `--no-<name>` does; `exact` names other options of the verbs that git takes exactly although they abbreviate `name`.
    private struct UndoingOption {
        let name: String
        let positive: Undo
        let negated: Undo
        let exact: Set<String>
        let pin: Bool    // the refusal is for a pin's key rather than an inserted flag (for the note's table only)

        init(_ name: String, positive: Undo, negated: Undo = .never, exact: Set<String> = [], pin: Bool = false) {
            self.name = name
            self.positive = positive
            self.negated = negated
            self.exact = exact
            self.pin = pin
        }
    }

    private static let recurseSubmodules = UndoingOption(
        "recurse-submodules", positive: .unlessValue(["no", "false", "off"], valueless: false))
    private static let diffPrograms: [UndoingOption] = [
        UndoingOption("ext-diff", positive: .always),
        UndoingOption("textconv", positive: .always, exact: ["text"]),
        UndoingOption("submodule", positive: .unlessValue(["short"], valueless: false), pin: true),
    ]
    private static let colours: [UndoingOption] = [
        UndoingOption("color", positive: .unlessValue(["never", "false", "no", "off"], valueless: false)),
        UndoingOption("color-words", positive: .always),
        UndoingOption("word-diff", positive: .onlyValue(["color"])),
    ]
    private static let ignoreSubmodules = UndoingOption(
        "ignore-submodules", positive: .unlessValue(["dirty", "all"], valueless: true), negated: .always)
    private static let verifySignatures = UndoingOption(
        "verify-signatures", positive: .always, exact: ["verify"], pin: true)
    private static let autostash = UndoingOption("autostash", positive: .always)
    private static let uploadPack = UndoingOption("upload-pack", positive: .always, negated: .always)
    /// Round 6e (review A2, A2-6): the runner inserts `--ref-format=files` after `init` and `clone` inside an
    /// agent-writable root; a caller's own value other than `files` (also `--ref-format <value>`, the valueless form)
    /// and `--no-ref-format` (git then falls back to `GIT_DEFAULT_REF_FORMAT` and `init.defaultRefFormat`: 2.47.3,
    /// `--ref-format=files --no-ref-format` made a reftable repository) undo it. Refused for every `init` and `clone`.
    private static let refFormat = UndoingOption(
        "ref-format", positive: .unlessValue(["files"], valueless: false), negated: .always)

    /// Review 1, MF2: per verb, the long options that undo a flag `verbFlags` or `subcommandFlags` inserts, or override a
    /// fixed pin (`submodule.recurse`, `log.showSignature`, `merge.verifySignatures`, `fetch.writeCommitGraph`,
    /// `core.splitIndex`, `diff.submodule`). `recurse-submodules` is refused for every verb (pin a10).
    private static let undoingOptions: [String: [UndoingOption]] = [
        "fetch": [
            uploadPack, UndoingOption("recurse-submodules-default", positive: .unlessValue(["no", "false", "off"],
                                                                                         valueless: false)),
            UndoingOption("write-fetch-head", positive: .always),
            UndoingOption("write-commit-graph", positive: .always, pin: true),
        ],
        "pull": [uploadPack, autostash, verifySignatures],
        "ls-remote": [uploadPack, UndoingOption("exec", positive: .always, negated: .always)],
        "clone": [uploadPack, UndoingOption("recursive", positive: .unlessValue(["no", "false", "off"], valueless: false),
                                           pin: true), refFormat],
        "init": [refFormat],
        "push": [
            UndoingOption("receive-pack", positive: .always, negated: .always),
            UndoingOption("exec", positive: .always, negated: .always),
        ],
        "diff": diffPrograms + colours + [ignoreSubmodules],
        "log": diffPrograms + colours + [UndoingOption("show-signature", positive: .always, pin: true)],
        "show": diffPrograms + colours + [UndoingOption("show-signature", positive: .always, pin: true)],
        "whatchanged": diffPrograms + [UndoingOption("show-signature", positive: .always, pin: true)],
        "diff-tree": diffPrograms,
        "diff-index": diffPrograms + [ignoreSubmodules],
        "diff-files": diffPrograms + [ignoreSubmodules],
        "status": [ignoreSubmodules],
        "blame": [UndoingOption("textconv", positive: .always)],
        "rebase": [autostash],
        "merge": [autostash, verifySignatures],
        "checkout": [UndoingOption("quiet", positive: .never, negated: .always)],
        "switch": [UndoingOption("quiet", positive: .never, negated: .always)],
        "stash": [UndoingOption("quiet", positive: .never, negated: .always)],
        "update-index": [UndoingOption("split-index", positive: .always, pin: true)],
    ]

    /// Options whose value may be the next argument, so that a following `--` or `--end-of-options` is that value and
    /// not the end of the options. Over-inclusive on purpose: a wrong entry only makes the scan go on (and refuse more).
    /// Round 6d (R6-6): checked once against every verb `verbFlags` and `subcommandFlags` insert a flag for (`diff`, `log`,
    /// `show`, `blame`, `status`, `diff-index`, `diff-files`, `fetch`, `pull`, `ls-remote`, `clone`, `checkout`, `switch`,
    /// `push`, `rebase`, `merge`, `stash apply|pop`) and `init`, by their `-h` listings on git 2.47.3 (every `--x <value>`
    /// and `-x <value>` form) and `builtin/clone.c` at v2.54.0 (`--revision`, 2.49 and later): `-l` (diff),
    /// `bundle-uri`, `revision`, `ref-format`, `object-format`, `initial-branch` (clone, init), `color-moved-ws`,
    /// `diff-algorithm`, `output-indicator-*`, `ws-error-highlight` (diff family), `contents`, `ignore-rev`,
    /// `ignore-revs-file` (blame), `create`, `force-create` (switch), `whitespace` (rebase) were missing.
    private static let separateValueShort: Set<String> = [
        "-m", "-F", "-C", "-c", "-X", "-s", "-x", "-o", "-b", "-B", "-O", "-S", "-G", "-L", "-j", "-u", "-n", "-e", "-I",
        "-t", "-U", "-l",
    ]
    private static let separateValueLong: [String] = [
        "bundle-uri", "revision", "ref-format", "object-format", "initial-branch", "color-moved-ws", "diff-algorithm",
        "output-indicator-context", "output-indicator-new", "output-indicator-old", "ws-error-highlight", "contents",
        "ignore-rev", "ignore-revs-file", "create", "force-create", "whitespace",
        "message", "file", "onto", "exec", "strategy", "strategy-option", "upload-pack", "receive-pack", "origin",
        "branch", "reference", "reference-if-able", "depth", "shallow-since", "shallow-exclude", "deepen",
        "server-option", "jobs", "author", "committer", "grep", "format", "since", "until", "after", "before",
        "into-name", "template", "separate-git-dir", "config", "filter", "negotiation-tip", "refmap", "push-option",
        "repo", "output", "pathspec-from-file", "date", "cleanup", "trailer", "fixup", "squash", "reuse-message",
        "reedit-message", "skip", "max-count", "sort", "points-at", "contains", "merged", "no-merged", "set-upstream-to",
        "orphan", "conflict", "word-diff-regex", "anchored", "find-object", "encoding", "decorate-refs",
        "decorate-refs-exclude", "exclude", "glob", "branches", "tags", "remotes", "min-parents", "max-parents",
        "abbrev", "inter-hunk-context", "unified", "stat-width", "stat-name-width", "stat-graph-width", "stat-count",
        "relative", "line-prefix", "src-prefix", "dst-prefix", "ignore-matching-lines", "rotate-to", "skip-to",
        "untracked-files", "column", "recurse-submodules-default", "submodule-prefix", "upstream", "track", "shallow-file",
    ]

    /// Whether `argument` is an option whose value may be the next argument. Round 6d (review 10): read by bytes.
    /// Round 6h (Y6g-4, the three-byte rule of H3-D148): a long option abbreviated to `--` and one byte counts too (it
    /// needed two bytes after `--`); git takes such a prefix when it is unique for the verb. Over-inclusive only: the scan
    /// then goes on past the `--` that follows it.
    private static func takesSeparateValue(_ argument: String) -> Bool {
        if separateValueShort.contains(where: { HostPathBytes.same($0, argument) }) { return true }
        // Round 6h (Y6g-4): a short cluster whose LAST byte is such a letter (`-qm`): git gives that letter the next
        // argument as its value. Over-inclusive where an earlier letter already took the rest as its own value.
        let bytes = Array(argument.utf8)
        if bytes.count > 2, bytes[0] == 0x2D, bytes[1] != 0x2D, let last = bytes.last,
           separateValueShort.contains(where: { Array($0.utf8) == [0x2D, last] })
        {
            return true
        }
        guard let name = ArgBytes.dropping("--", from: argument), !ArgBytes.contains(argument, byte: ArgBytes.equals)
        else { return false }
        guard name.utf8.count >= 1 else { return false }
        return separateValueLong.contains { ArgBytes.hasPrefix($0, name) }
    }

    /// How `argument` reads as `option` under git's long-option parser (`parse_long_opt`, which also takes a unique
    /// prefix, `--no-<prefix>`, and a prefix of `no-`): nil when it is not that option, else whether it is the negated
    /// form and its attached value. An ambiguous prefix matches too: git refuses it anyway. Round 6d (review 10): cut at
    /// the first `=` BYTE and compared by bytes, as git's parser does (`--upload-pack=` followed by a combining mark is one
    /// cluster to Swift, and was read as an unknown option while git takes the mark as the value's first character).
    private static func reading(_ argument: String, as option: UndoingOption) -> (negated: Bool, value: String?)? {
        guard let body = ArgBytes.dropping("--", from: argument), !body.isEmpty else { return nil }
        let (name, value) = ArgBytes.split(body, atFirst: ArgBytes.equals)
        guard !name.isEmpty, !option.exact.contains(where: { HostPathBytes.same($0, name) }) else { return nil }
        if ArgBytes.hasPrefix(option.name, name) { return (false, value) }
        if let negated = ArgBytes.dropping("no-", from: name) {
            if !negated.isEmpty, ArgBytes.hasPrefix(option.name, negated) { return (true, value) }
        }
        if ArgBytes.hasPrefix("no-", name) { return (true, value) }
        return nil
    }

    /// Values compared as git compares them (`strcasecmp`, `git_parse_maybe_bool`): ASCII case only (round 6d).
    private static func undoes(_ undo: Undo, value: String?) -> Bool {
        switch undo {
        case .never: return false
        case .always: return true
        case .unlessValue(let safe, let valueless):
            guard let value else { return !valueless }
            let folded = ArgBytes.asciiLowercased(value)
            return !safe.contains { HostPathBytes.same($0, folded) }
        case .onlyValue(let values):
            guard let value else { return false }
            let folded = ArgBytes.asciiLowercased(value)
            return values.contains { HostPathBytes.same($0, folded) }
        }
    }

    /// Review 1, MF2: the first caller option after the verb (before `--` or `--end-of-options` that is not an option's
    /// value) that undoes an inserted flag or overrides a pin, as the fixed refusal text `<verb> --[no-]<name>`; nil when
    /// none. `clone -u <program>` (and a cluster holding `u`) is `--upload-pack`.
    ///
    /// Round 6f (D-2; ported from the package's h3-sdk-fix-6-r2, h3-sdk-linux-1 V1): for a verb that hands what follows the
    /// marker to a second git command AS OPTIONS (`forwardsPastMarkers`: `pull`, `remote update`, `remote add`, all to
    /// `fetch`), neither `--` nor `--end-of-options` ends the scan, and `fetch`'s own table applies as well (`pull
    /// --end-of-options --upload-pack=<program> <src> main` ran the program on six git versions). A `worktree add` that
    /// names its new branch after the path is refused first when that name starts with `-` (`forwardedBranchName`).
    private static func refusedUndoingOption(verb: String, rest: [String]) -> String? {
        if let refused = forwardedBranchName(verb: verb, rest: rest) { return refused }
        // The verb shown is the table's own key (H3-D119: never a caller's byte); a verb outside the table shows none.
        let entry = undoingOptions.first { $0.key == verb }
        let forwards = forwardsPastMarkers(verb: verb, rest: rest)
        let options = [recurseSubmodules] + (entry?.value ?? []) + (forwards ? (undoingOptions["fetch"] ?? []) : [])
        let shown = entry.map { $0.key + " " } ?? ""
        // `merge -m <message>` (and `-F <file>`): git always takes the next argument as the value, so a message that reads
        // like an option (a session title) is not refused. Only for `merge`, where these options always take a value.
        let messageOptions: Set<String> = verb == "merge" ? ["-m", "-F", "--message", "--file"] : []
        var previous: String?
        var isValue = false
        for argument in rest {
            defer { previous = argument }
            if isValue {
                isValue = false
                continue
            }
            if argument == "--" || argument == "--end-of-options" {
                if let previous, takesSeparateValue(previous) { continue }
                if forwards { continue }   // round 6f (D-2): git hands what follows to `fetch` as options
                break
            }
            if messageOptions.contains(argument) {
                isValue = true
                continue
            }
            // A short cluster holding the byte `u` (round 6d, review 10: `-xu` followed by a combining mark is `-x`, then
            // `-u` with the mark as its value, to git; as `Character`s the `u` was not found).
            if verb == "clone", HostPathBytes.startsWithDash(argument), !ArgBytes.hasPrefix(argument, "--"),
               argument.utf8.count > 1, argument.utf8.dropFirst().contains(0x75)
            {
                return "clone -u"
            }
            // An exact name wins over an abbreviation, as in git (`--color` is `--color`, not short for `--color-words`).
            let matches = options.compactMap { option in reading(argument, as: option).map { (option: option, read: $0) } }
            let name = ArgBytes.split(ArgBytes.dropping("--", from: argument) ?? "", atFirst: ArgBytes.equals).head
            let exact = matches.filter {
                HostPathBytes.same($0.option.name, name) || HostPathBytes.same("no-" + $0.option.name, name)
            }
            for match in exact.isEmpty ? matches : exact {
                if undoes(match.read.negated ? match.option.negated : match.option.positive, value: match.read.value) {
                    return shown + "--" + (match.read.negated ? "no-" : "") + match.option.name
                }
            }
        }
        return nil
    }

    /// H3 landing 1b (the origin pin rule; plan D-10): the fixed refusal text for a call in a location that is not
    /// exempt that would let the repository, not the app, decide where a network call goes; nil when none. Never the
    /// caller's spelling (H3-D119).
    /// - `push` with `-u`, `--set-upstream` (or a prefix git accepts as it) or a short cluster holding `u`, before the
    ///   marker: `--set-upstream` (a pinned push writes no `branch.*` key into the repository).
    /// - `push`, `fetch`, `ls-remote` and `pull` whose repository operand, the argument right after `--end-of-options`, is
    ///   missing or is not an address (`HostGitOriginPinRules.isURLShaped`): `remote name`. A call with no marker is
    ///   refused too (the repository operand cannot then be told from an option's value). A bundle fetch is not a network
    ///   call (`bundleSourceQualifies`) and is never refused here.
    /// - `remote update` (it fetches every remote the repository names): `remote update`.
    private static func originRefusal(verb: String, rest: [String], isBundle: Bool) -> String? {
        switch verb {
        case "push", "fetch", "ls-remote", "pull":
            if verb == "push" {
                let marker = rest.firstIndex(of: "--end-of-options") ?? rest.firstIndex(of: "--") ?? rest.endIndex
                for argument in rest[..<marker] {
                    if argument == "-u" || argument == "--set-upstream" { return "--set-upstream" }
                    let bytes = Array(argument.utf8)
                    if bytes.count >= 4, bytes.starts(with: Array("--".utf8)), "--set-upstream".hasPrefix(argument) {
                        return "--set-upstream"
                    }
                    if bytes.count > 1, bytes[0] == UInt8(ascii: "-"), bytes[1] != UInt8(ascii: "-"),
                       bytes.dropFirst().contains(UInt8(ascii: "u"))
                    {
                        return "--set-upstream"
                    }
                }
            }
            if isBundle { return nil }
            guard let marker = rest.firstIndex(of: "--end-of-options"), marker + 1 < rest.count,
                  HostGitOriginPinRules.isURLShaped(rest[marker + 1])
            else { return "remote name" }
            return nil
        case "remote":
            if let subcommand = rest.first(where: { !HostPathBytes.startsWithDash($0) }),
               HostPathBytes.same(subcommand, "update")
            {
                return "remote update"
            }
            return nil
        default:
            return nil
        }
    }

    /// Round 6f (D-2; the package's `forwardsPastMarkers`, HostGitHardening.swift:1071 in `hydrangea/`): the forms that
    /// hand the arguments after `--` or `--end-of-options` to a second git command as options, measured with a marker
    /// program as `--upload-pack` (2.47.3; also 2.39.5, 2.43.7, 2.44.4, 2.45.4, 2.56.1 for `pull` and `remote update`):
    /// `pull` (to `fetch`, after either marker); `remote update` (to `fetch`); `remote add` (the remote's NAME, after
    /// either marker, is `fetch`'s first argument with `-f`/`--fetch`; every `remote add`, since `-f` has abbreviations).
    /// Every other form tried takes the next argument as an operand. The sub-command is the first argument that does not
    /// start with the byte `-`.
    private static func forwardsPastMarkers(verb: String, rest: [String]) -> Bool {
        switch verb {
        case "pull":
            return true
        case "remote":
            guard let subcommand = rest.first(where: { !HostPathBytes.startsWithDash($0) }) else { return false }
            return HostPathBytes.same(subcommand, "update") || HostPathBytes.same(subcommand, "add")
        default:
            return false
        }
    }

    /// Round 6f (D-2; the package's `forwardedBranchName`, HostGitHardening.swift:1088 in `hydrangea/`): `worktree add
    /// <path>` with no `-b`, `-B`, `--detach`/`-d` or `--orphan[=]` names its new branch after the path's last component
    /// and creates it with a child `git branch <name> <commit>`, no `--` before the name (E: `worktree add
    /// <dir>/--zz-unknown`, with or without `--end-of-options`, failed in `git branch`'s option parser). The fixed refusal
    /// text `worktree add` when that name would start with `-` (the last component as git takes it: trailing `/` bytes
    /// dropped, cut at the byte `/`); nil otherwise. An option not known here (a cluster, an abbreviation) only makes the
    /// check run where it might not be needed. The app's own `worktree add` calls always pass `-b` or `--detach`.
    ///
    /// Round 6h (review Y, Y6g-4; the package's h3-sdk-fix-8 S7-5): (1) `--reason` as git's parser reads it, abbreviations
    /// of at least three bytes included (`--r`, `--re`: `spellsLongOption`), takes the next argument as its value, so that
    /// value is never taken for the path (`worktree add --lock --re r <dir>/-x` passed: git 2.39 to 2.47 take `--re` as
    /// `--reason`). (2) A branch named explicitly (`-b`/`-B`: the next argument, or the rest of a short cluster, `-bname`,
    /// `-fb name`; `explicitBranchName`) whose name starts with `-` is refused: git hands that name to the same child `git
    /// branch` with no `--`. (3) git parses options after operands too (`worktree add <dir> -b <name>`), so every argument
    /// is read before the decision: an explicit name anywhere is checked, and the derived name (the first operand's last
    /// component) only when no `-b`, `-B`, `--detach`/`-d` or `--orphan` was given.
    ///
    /// Round 6i (review Y, Y6h-4; fact Y-F3): with no `-b`, `-B`, `-d`/`--detach` or `--orphan` (exact or as git
    /// abbreviates them) and exactly two operands, a second operand (the commit-ish) whose first byte is `-` is refused:
    /// git's guess of a remote branch then runs a child `git branch` with that word as an option (`-m` re-pointed the main
    /// checkout's branch, measured).
    ///
    /// Round 6j (review Y, Y6i-4; H3-D192; supersedes the exemption of round 6i's rule): the options no longer matter to
    /// that rule. A second operand that starts with `-` is refused after any options (measured on Apple git 2.54: `-b nb`,
    /// `--detach --no-detach` and `--orphan --no-orphan` let git rename the current branch), and `--no-detach` and
    /// `--no-orphan` (exact or abbreviated) clear the exemption of the DERIVED name that `--detach` and `--orphan` set.
    private static func forwardedBranchName(verb: String, rest: [String]) -> String? {
        guard verb == "worktree", let first = rest.first, HostPathBytes.same(first, "add") else { return nil }
        var index = 1
        var optionsEnded = false
        var namesNoDerivedBranch = false
        var path: String?
        var operands: [String] = []
        while index < rest.count {
            let argument = rest[index]
            index += 1
            if !optionsEnded {
                if argument == "--" || argument == "--end-of-options" {
                    optionsEnded = true
                    continue
                }
                if let named = explicitBranchName(argument, next: index < rest.count ? rest[index] : nil) {
                    if named.name.first == 0x2D { return "worktree add" }
                    if named.tookNext { index += 1 }
                    namesNoDerivedBranch = true
                    continue
                }
                // Round 6j (review Y, Y6i-4; H3-D192): git's `--detach` and `--orphan` are booleans, so `--no-detach` and
                // `--no-orphan` exist and the last one wins: after one of them git derives the branch name again. Any
                // spelling (exact or an abbreviation) clears what an earlier option set; over-refusal only.
                if ["--no-detach", "--no-orphan"].contains(where: { HostPathBytes.same($0, argument) })
                    || spellsLongOption(argument, "--no-detach") || spellsLongOption(argument, "--no-orphan")
                {
                    namesNoDerivedBranch = false
                    continue
                }
                if ["--detach", "-d", "--orphan"].contains(where: { HostPathBytes.same($0, argument) })
                    || ArgBytes.hasPrefix(argument, "--orphan=")
                {
                    namesNoDerivedBranch = true
                    continue
                }
                if spellsLongOption(argument, "--reason") {
                    index += 1
                    continue
                }
                if HostPathBytes.startsWithDash(argument), !HostPathBytes.same(argument, "-") { continue }
            }
            operands.append(argument)
            if path == nil { path = argument }
        }
        // Round 6j (H3-D192; measured: `-b nb`, `--detach --no-detach` and `--orphan --no-orphan` all let git rename the
        // current branch): a second operand that starts with `-` is refused whatever the options before it say (the
        // `-b`/`--detach` exemption of round 6i is gone). No ref name starts with `-`, so an honest call loses nothing.
        if operands.count >= 2, operands[1].utf8.first == 0x2D { return "worktree add" }
        guard !namesNoDerivedBranch, let path else { return nil }
        var bytes = Array(path.utf8)[...]
        while bytes.last == HostPathBytes.slash { bytes = bytes.dropLast() }
        let name = bytes.lastIndex(of: HostPathBytes.slash).map { bytes[($0 + 1)...] } ?? bytes
        return name.first == 0x2D ? "worktree add" : nil
    }

    /// Round 6h (Y6g-4; the package's `explicitBranchName`): the branch a `worktree add` argument names explicitly, as git's
    /// parser reads a short cluster holding `b` or `B` (`-b`, `-B`, `-fb`, `-bname`): the bytes after that letter, else
    /// `next` (empty when there is none; `tookNext` then says the next argument is that value). Nil for every other
    /// argument (a long option, an operand, a cluster without `b`/`B`). Over-inclusive where `b` is another letter's value
    /// (`worktree add` has no other short option that takes one).
    private static func explicitBranchName(_ argument: String, next: String?) -> (name: [UInt8], tookNext: Bool)? {
        let bytes = Array(argument.utf8)
        guard bytes.count >= 2, bytes[0] == 0x2D, bytes[1] != 0x2D,
              let at = bytes.firstIndex(where: { $0 == 0x62 || $0 == 0x42 })
        else { return nil }
        let attached = bytes[(at + 1)...]
        if !attached.isEmpty { return (Array(attached), false) }
        return (Array((next ?? "").utf8), next != nil)
    }

    // MARK: - Private: verb flags (3.6.2)

    private static func verbFlags(verb: String, rest: [String], isBundle: Bool) -> [String] {
        let noExternalPrograms = ["--no-ext-diff", "--no-textconv", "--no-color"]
        switch verb {
        case "diff":
            let noIndex = HostGitArgv.beforeDoubleDash(rest).contains("--no-index")
            return noExternalPrograms + (noIndex ? [] : ["--ignore-submodules=dirty"])
        case "log", "show":
            return noExternalPrograms
        case "blame":
            return ["--no-textconv"]
        case "status", "diff-index", "diff-files":
            return ["--ignore-submodules=dirty"]
        case "fetch":
            // A bundle has no upload-pack to name (git warns that the option is ignored), but the recursion flag stays
            // (review 1, MF1). Review 1, SF2: no `FETCH_HEAD` in the repository's git directory, which git opens by name
            // and follows a link at; no app caller reads it (git >= 2.29).
            return (isBundle ? [] : ["--upload-pack=git-upload-pack"])
                + ["--no-recurse-submodules", "--no-write-fetch-head"]
        case "pull":
            // Review 5, M1 (second line): `pull` hands `--no-autostash` to the merge or rebase it starts. `pull` needs
            // `FETCH_HEAD` (it merges what the fetch wrote there), so it gets no `--no-write-fetch-head`; no app caller
            // runs `pull`.
            return (isBundle ? [] : ["--upload-pack=git-upload-pack"]) + ["--no-recurse-submodules", "--no-autostash"]
        case "ls-remote", "clone":
            return isBundle ? [] : ["--upload-pack=git-upload-pack"]
        case "checkout", "switch":
            // Review 1, MF3: after switching branches (or detaching) git lists the local changes, a work-tree diff that
            // honours `.gitmodules`' `ignore = none` over pin a17 and starts `git status` inside a populated submodule,
            // under that submodule's own config. `--quiet` skips that listing; it is valid in every form (the path forms
            // `checkout <tree> -- <paths>` start no such child either way).
            return ["--quiet"]
        case "push":
            return ["--receive-pack=git-receive-pack", "--no-recurse-submodules"]
        case "rebase":
            // Review 5, M1: an autostash runs `stash create` and `stash apply`, whose status enters a populated
            // submodule and runs that submodule's own filter. Only a rebase that starts gets it: git refuses any other
            // argument beside `--continue`, `--abort`, `--skip`, `--quit`, `--edit-todo` or `--show-current-patch`.
            return startsOperation(rest, actions: rebaseActions) ? ["--no-autostash"] : []
        case "merge":
            // The same, second line (`merge.autostash`); `--abort`, `--continue` and `--quit` take no other argument.
            return startsOperation(rest, actions: mergeActions) ? ["--no-autostash"] : []
        default:
            return []
        }
    }

    /// Flags placed after a verb's sub-command rather than after the verb: `stash apply|pop --quiet` (review 5, M1).
    /// Without it git ends with a long-format `status`, which enters a populated submodule whose `.gitmodules` says
    /// `ignore = none` and runs that submodule's own filter. Only `apply` and `pop`: on `show` it changes the meaning (a
    /// silent diff), `create` takes it as a message, `branch` and `clear` reject it, and the rest have no status.
    private static func subcommandFlags(verb: String, rest: [String]) -> [String] {
        guard verb == "stash", let subcommand = rest.first, subcommand == "apply" || subcommand == "pop" else { return [] }
        return ["--quiet"]
    }

    private static let rebaseActions: Set<String> = [
        "--continue", "--abort", "--skip", "--quit", "--edit-todo", "--show-current-patch",
    ]
    private static let mergeActions: Set<String> = ["--abort", "--continue", "--quit"]

    /// False only for an action given alone, the one form git accepts it in; anything else starts the operation or is
    /// refused by git whatever is inserted. An abbreviated action (`--abo`) gets the flag and is refused by git.
    private static func startsOperation(_ rest: [String], actions: Set<String>) -> Bool {
        !(rest.count == 1 && actions.contains(rest[0]))
    }

    // MARK: - Private: the environment (3.6.4, 3.12.3)

    private static let deniedInheritedKeys: Set<String> = Set(absentKeys).union([
        "GIT_CONFIG_COUNT", "GIT_SSH", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY",
        // Set by the rule where it applies, so an inherited value never stands in for it.
        "GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_NO_LAZY_FETCH",
        // A pathspec means what the app's code says: an inherited glob, no-glob or case switch changes how the app's
        // pathspecs match, and beside the landing's `GIT_LITERAL_PATHSPECS` makes git die. The caller's own are kept.
        "GIT_LITERAL_PATHSPECS", "GIT_GLOB_PATHSPECS", "GIT_NOGLOB_PATHSPECS", "GIT_ICASE_PATHSPECS",
    ])

    /// Always absent after the caller's environment is merged, whoever set them: each moves where git reads objects,
    /// refs, attributes, the index's layout, templates or programs from, or where its standard streams go, and no app
    /// caller needs one (`GIT_OBJECT_DIRECTORY` is set by the rule for a located call and absent for any other).
    private static let absentKeys = [
        "GIT_EXTERNAL_DIFF", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG", "GIT_PROXY_COMMAND",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_EXEC_PATH", "GIT_TEMPLATE_DIR", "GIT_CEILING_DIRECTORIES",
        "GIT_NAMESPACE", "GIT_REPLACE_REF_BASE", "GIT_SHALLOW_FILE", "GIT_GRAFT_FILE", "GIT_QUARANTINE_PATH",
        "GIT_ATTR_SOURCE", "GIT_INDEX_VERSION", "GIT_REDIRECT_STDIN", "GIT_REDIRECT_STDOUT", "GIT_REDIRECT_STDERR",
        // Round 4b (git 2.56, `setup.c`): overrides the repository's `extensions.refStorage`, payload (a location) included.
        "GIT_REFERENCE_BACKEND",
        // Round 6e (review A2, A2-6; git 2.44 `setup.c`): the ref format of every `init` and `clone` that names none, so
        // `reftable` would make the app's own new repositories ones it then refuses inside a root (M15).
        "GIT_DEFAULT_REF_FORMAT",
    ]

    /// Absent whoever set them: git honours `GIT_TEST_*` outside its own tests (`GIT_TEST_INDEX_THREADS` beats a18's pin,
    /// V on 2.47.3; `GIT_TEST_SPLIT_INDEX` writes a split index the checked copy refuses).
    private static let absentPrefix = "GIT_TEST_"

    /// Round 6h (Y6g-5, H3-D168): the three trace2 targets turned off, for the inert queries of a located repository that
    /// is not exempt (`baseEnvironment`).
    static let trace2Disabled: [String: String] = ["GIT_TRACE2": "0", "GIT_TRACE2_EVENT": "0", "GIT_TRACE2_PERF": "0"]

    private static func baseEnvironment(
        _ request: HostGitSpawnRequest, verb: String?, isBundle: Bool, searchPath: [String]
    ) -> [String: String] {
        let inherited = request.inheritedEnvironment
        let exempt = request.keepsRepositoryPrograms

        var environment = inherited.filter { key, _ in
            if exempt && key == "GIT_SSH" { return true }   // e7: the user's, ranked below core.sshCommand as today
            if deniedInheritedKeys.contains(key) || ArgBytes.hasPrefix(key, absentPrefix) { return false }
            return !ArgBytes.hasPrefix(key, "GIT_CONFIG_KEY_") && !ArgBytes.hasPrefix(key, "GIT_CONFIG_VALUE_")
        }

        // GIT_SSH_COMMAND (3.6.4): the caller's wins through the merge below.
        if exempt {
            environment["GIT_SSH_COMMAND"] = inherited["GIT_SSH_COMMAND"]
        } else if let value = inherited["GIT_SSH_COMMAND"] {
            environment["GIT_SSH_COMMAND"] = value
        } else if let value = request.userPrograms.sshCommand {
            environment["GIT_SSH_COMMAND"] = value
        } else if let value = inherited["GIT_SSH"], !value.isEmpty {
            environment["GIT_SSH_COMMAND"] = shellQuoted(value)
        } else {
            // A bare `ssh` still beats a repository `core.sshCommand`; git finds it on the filtered PATH.
            environment["GIT_SSH_COMMAND"] =
                HostGitExecutables.locate("ssh", in: searchPath, trust: request.trust).map(shellQuoted) ?? "ssh"
        }

        // The profile's own keys (3.12.3) and the no-location global file (3.12.2); an inert query keeps the user's.
        var profileKeys: [String: String] = [:]
        switch request.profileKind {
        case .appOwned:
            profileKeys["GIT_CONFIG_NOSYSTEM"] = "1"
            profileKeys["GIT_CONFIG_GLOBAL"] = request.readLocation?.globalConfigPath ?? request.noLocationGlobalConfigPath
        case .noLocation:
            profileKeys["GIT_CONFIG_NOSYSTEM"] = "1"
            profileKeys["GIT_CONFIG_GLOBAL"] = request.noLocationGlobalConfigPath
        case .inertQuery:
            break
        }

        var allowed = networkProtocols
        let bundleVerb = verb.map { ["fetch", "clone", "ls-remote"].contains($0) } ?? false
        if request.policy.allowsLocalClone || (bundleVerb && isBundle) { allowed += ":file" }

        var locked: [String: String] = [
            "PATH": searchPath.joined(separator: pathSeparator),
            "GIT_ALLOW_PROTOCOL": allowed,
            "GIT_PAGER": "cat",
            "GIT_EDITOR": "true",
            "GIT_SEQUENCE_EDITOR": "true",
            "GIT_ASKPASS": "",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_OPTIONAL_LOCKS": "0",
        ]
        var removed = absentKeys
        if let location = request.location {
            locked["GIT_DIR"] = location.gitDirectory
            locked["GIT_COMMON_DIR"] = request.profileKind == .appOwned
                ? (request.readLocation?.commonDirectory ?? location.commonDirectory) : location.commonDirectory
            if let workTree = location.workTree {
                locked["GIT_WORK_TREE"] = workTree
            } else {
                removed.append("GIT_WORK_TREE")
                // A bare location: with `GIT_COMMON_DIR` set git never applies `core.bare` from the config
                // (`check_repository_format_gently` skips it when a common directory is given) and takes the working
                // directory, the git directory itself, as an implicit work tree. `git --bare` sets this switch for the same
                // reason (integration round 4a, E4/E24, measured on git 2.54.0).
                locked["GIT_IMPLICIT_WORK_TREE"] = "0"
            }
            locked["GIT_OBJECT_DIRECTORY"] = location.commonDirectory + "/objects"
            // Round 6f (review RB, RB-3; H3-D129): `refs/replace/<oid>` is written by agents in a repository that is not
            // exempt, and git reads it wherever it reads an object (a `read-tree <base>` into the app's scratch index
            // loaded the replacement's tree, which the promotion then committed onto the user's base). git honours the
            // variable over `core.useReplaceRefs` (`replace_refs_enabled`); locked, so no caller loosens it. Every
            // located call, profiled and inert alike; an exempt repository keeps plain git's behaviour.
            if !exempt { locked["GIT_NO_REPLACE_OBJECTS"] = "1" }
            // Round 6h (audit AU-4, H3-D168): git's advice lines ("hint: … use \"git …\"") put git commands into the
            // texts that quote git's stderr, and an agent can shape what git echoes there. git 2.46 and later print none
            // with the variable at `0` (git(1) `GIT_ADVICE`); older git ignores it and keeps its hints (stated). Locked,
            // for every located call of a repository that is not exempt (an exempt one keeps plain git's behaviour).
            if !exempt { locked["GIT_ADVICE"] = "0" }
            // Round 6h (review Y, Y6g-5; H3-D168; the package's h3-sdk-fix-8 S7-4): an inert query keeps the user's
            // system and global files and the inherited environment, where a trace2 target together with
            // `trace2.configParams` (or `GIT_TRACE2_CONFIG_PARAMS`) makes git read the repository's config WITH its
            // includes before the verb runs (`trace2_cmd_list_config` → `read_early_config`); `--no-pager`,
            // `--no-includes` and `--global` do not stop it (measured on 2.39.5, 2.47.3, 2.54.0, 2.56.1: an included FIFO
            // held the read). A non-empty value beats a `trace2.*Target` setting and `0` turns the target off (an empty
            // value would not override it), so with the three targets at `0` that read never happens. These are the
            // unprofiled reads (`rev-parse`, `worktree list`) and the runner's probes (the programs probe and the
            // listings B and C run as inert queries, `GitRunner.makeProbe`). Locked over the caller's values. Profiled
            // calls read the app-owned `S` and keep the user's trace2. The user's loss: no trace2 output for these reads
            // of Nucleic's (`GIT_TRACE2_CONFIG_PARAMS`, `GIT_TRACE2_ENV_VARS` and the other trace2 variables are kept,
            // but without a target they write nothing).
            if !exempt, request.profileKind == .inertQuery { locked.merge(trace2Disabled) { _, new in new } }
        } else {
            removed += ["GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_OBJECT_DIRECTORY"]
            // Round 6i (review Y §7 X2): a call with no location (an `init` or `clone` into an agent-writable root, and
            // every other no-location call) gets the same two locks: there is no exempt repository for it, so always.
            if !exempt {
                locked["GIT_ADVICE"] = "0"
                locked.merge(trace2Disabled) { _, new in new }
            }
        }
        if request.profileKind == .inertQuery || request.originLazyFetchOff {
            // S3: also every profiled call in a location the pin governs that has no pin: no repository-written address
            // is ever contacted for a missing object.
            locked["GIT_NO_LAZY_FETCH"] = "1"
        } else {
            removed.append("GIT_NO_LAZY_FETCH")
        }
        locked.merge(profileKeys) { _, new in new }

        environment.merge(locked) { _, new in new }
        environment.merge(request.callerEnvironment) { _, new in new }
        // The locked keys again, so that no caller can loosen them.
        environment.merge(locked) { _, new in new }
        for key in removed { environment.removeValue(forKey: key) }
        return environment.filter { !ArgBytes.hasPrefix($0.key, absentPrefix) }
    }

    private static var pathSeparator: String {
        #if os(Windows)
        return ";"
        #else
        return ":"
        #endif
    }

    private static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Private: forms of a verb (3.3)

    private static func isReadForm(verb: String, rest: [String]) -> Bool {
        // `commit-tree` stays a read form with or without `-S`, `-S<key>`, `--gpg-sign` or `--gpg-sign=<key>` (round 6d,
        // item 6d): the class decides only the answer for "no repository" and the after-call record, and it changes none
        // of the pins. Rows d1 and d2 (the signing program, the format and the user's key) are in `prepare`'s variable
        // rows for every call outside an exempt location, whatever its verb, so a `commit-tree -S` already gets exactly
        // the pins of a porcelain `commit` (`GitRunnerRoundSixDTests.commitTreeSigningFlagGetsTheCommitPins`). Without a
        // flag `commit-tree` never starts a signing program, whatever `commit.gpgSign` says.
        let alwaysRead: Set<String> = [
            "status", "diff", "diff-files", "diff-index", "diff-tree", "ls-files", "ls-tree", "rev-parse", "rev-list",
            "log", "show", "cat-file", "merge-base", "for-each-ref", "show-ref", "name-rev", "describe", "blame", "grep",
            "check-ignore", "check-attr", "count-objects", "var", "version", "interpret-trailers", "commit-tree",
        ]
        if alwaysRead.contains(verb) { return true }
        let before = HostGitArgv.beforeDoubleDash(rest)
        switch verb {
        case "symbolic-ref":
            // Round 6g (review RC, RC6f-10): the resolver's own rule (one operand, reading options only); the exact
            // `-d`/`--delete`/`-m` test missed `-qd` and `--del`, which delete HEAD.
            return !HostGitLocationResolver.symbolicRefWrites(rest)
        case "config":
            return configIsReadForm(rest, allowingOtherSources: true)
        case "remote":
            return remoteIsReadForm(rest)
        case "worktree":
            return HostGitArgv.firstPositional(rest) == "list"
        case "branch":
            return before.contains { ["--list", "-l", "--show-current", "--contains", "--merged", "--no-merged"].contains($0) }
                || before.contains {
                    ArgBytes.hasPrefix($0, "--contains=") || ArgBytes.hasPrefix($0, "--merged=")
                        || ArgBytes.hasPrefix($0, "--no-merged=")
                }
        case "tag":
            return before.contains { $0 == "-l" || $0 == "--list" }
        case "hash-object":
            // Round 6i (review Y (a), C-4): `-w` also inside a short cluster (`-wt`, `-tw`) writes the object.
            return !before.contains { HostPathBytes.same($0, "-w") || shortClusterHolds($0, 0x77) }
        default:
            return false
        }
    }

    /// Every argument one of the fifteen forms (`--git-path` takes the next argument).
    private static func revParseIsInert(_ rest: [String]) -> Bool {
        var index = 0
        while index < rest.count {
            let argument = rest[index]
            if argument == "--git-path" {
                guard index + 1 < rest.count else { return false }
                index += 2
                continue
            }
            if ArgBytes.hasPrefix(argument, "--path-format=") {
                guard ["--path-format=absolute", "--path-format=relative"].contains(where: { HostPathBytes.same($0, argument) })
                else { return false }
            } else if let value = ArgBytes.dropping("--show-object-format=", from: argument) {
                guard ["storage", "input", "output"].contains(where: { HostPathBytes.same($0, value) }) else { return false }
            } else {
                guard argument != "--path-format", inertRevParseArguments.contains(argument) else { return false }
            }
            index += 1
        }
        return true
    }

    /// `config`'s read forms (3.3, H3-D96): exactly one of `--get`, `--get-all`, `--get-regexp`, `--get-urlmatch`,
    /// `--list`/`-l`, or a single key with no value; none of `--edit`/`-e`; and, for the inert list, none of `--blob` or
    /// `--file`/`-f`. Any option not known to be harmless makes it not a read form.
    private static func configIsReadForm(_ rest: [String], allowingOtherSources: Bool) -> Bool {
        let readActions: Set<String> = ["--get", "--get-all", "--get-regexp", "--get-urlmatch", "--list", "-l"]
        let harmless: Set<String> = [
            "--show-scope", "--show-origin", "--includes", "--no-includes", "-z", "--null", "--name-only", "--bool",
            "--int", "--bool-or-int", "--path", "--expiry-date", "--no-type", "--local", "--global", "--system",
            "--worktree", "--fixed-value",
        ]
        var action: String?
        var positionals = 0
        var afterDoubleDash = false
        var index = 0
        while index < rest.count {
            let argument = rest[index]
            index += 1
            if afterDoubleDash || !HostPathBytes.startsWithDash(argument) || argument == "-" {
                positionals += 1
                continue
            }
            if argument == "--" {
                afterDoubleDash = true
            } else if readActions.contains(argument) {
                guard action == nil || action == argument else { return false }
                action = argument
            } else if argument == "--blob" || argument == "--file" || argument == "-f" {
                guard allowingOtherSources, index < rest.count else { return false }
                index += 1
            } else if ArgBytes.hasPrefix(argument, "--blob=") || ArgBytes.hasPrefix(argument, "--file=") {
                guard allowingOtherSources else { return false }
            } else if argument == "--type" || argument == "--default" {
                guard index < rest.count else { return false }
                index += 1
            } else if ArgBytes.hasPrefix(argument, "--type=") || ArgBytes.hasPrefix(argument, "--default=")
                        || harmless.contains(argument) {
                continue
            } else {
                return false   // `--edit`, `-e`, every write action and every unknown option
            }
        }
        switch action {
        case nil: return positionals == 1
        case "--list", "-l": return positionals == 0
        case "--get-urlmatch": return positionals == 2
        default: return positionals == 1 || positionals == 2
        }
    }

    /// `remote` with no subcommand (only `-v`/`--verbose`), or `get-url`.
    private static func remoteIsReadForm(_ rest: [String]) -> Bool {
        for argument in rest {
            if argument == "-v" || argument == "--verbose" { continue }
            if HostPathBytes.startsWithDash(argument) { return false }
            return argument == "get-url"
        }
        return true
    }

    /// The source of a fetch, pull, clone or ls-remote: its first positional argument.
    ///
    /// Round 6i (review Y, Y6h-2; fact Y-F1): a classification that LOOSENS (a bundle source gets `file` and no
    /// `--upload-pack` pin) loosens only when every option before the source is known exactly FOR THIS VERB. Round 6h
    /// skipped a value after any option of one shared list, abbreviations included, so options that are booleans for
    /// `ls-remote` (`--t`, `--re`, `-b`) took the remote's name as their value and a later absolute file was read as a
    /// bundle. Now: `--end-of-options` or `--` makes the next argument the source; an exact member of the verb's value
    /// options skips its value (`--x=v` of a long one is one argument); an exact member of the verb's boolean options is
    /// one argument; ANY other argument starting with `-` (an abbreviation, a cluster, an option not listed here) answers
    /// nil: no bundle (the call keeps the pin and gets no `file`). The lists are git 2.56's documented options.
    private static func sourceArgument(verb: String, rest: [String]) -> String? {
        let (takesValue, flags) = sourceOptions(verb: verb)
        var index = 0
        while index < rest.count {
            let argument = rest[index]
            if argument == "--" || argument == "--end-of-options" {
                return index + 1 < rest.count ? rest[index + 1] : nil
            }
            if !HostPathBytes.startsWithDash(argument) || argument == "-" { return argument }
            if takesValue.contains(argument) {
                index += 2
                continue
            }
            if flags.contains(argument) {
                index += 1
                continue
            }
            if ArgBytes.hasPrefix(argument, "--") {
                let name = ArgBytes.split(argument, atFirst: ArgBytes.equals).head
                if !HostPathBytes.same(name, argument), takesValue.contains(name) || flags.contains(name) {
                    index += 1
                    continue
                }
            }
            return nil
        }
        return nil
    }

    /// Round 6i (Y6h-2): `sourceArgument`'s exact option lists for `verb`: the options that take a separate value, and the
    /// options that take none (a long one of either list may also come as `--x=v`). Empty for any other verb.
    private static func sourceOptions(verb: String) -> (takesValue: Set<String>, flags: Set<String>) {
        let transferValues: Set<String> = [
            "-o", "--server-option", "--upload-pack", "--depth", "--deepen", "--shallow-since", "--shallow-exclude",
            "-j", "--jobs", "--negotiation-tip", "--refmap", "--recurse-submodules-default", "--filter",
        ]
        let fetchFlags: Set<String> = [
            "-q", "--quiet", "-v", "--verbose", "--progress", "--no-progress", "--all", "--atomic", "-a", "--append",
            "-f", "--force", "-k", "--keep", "-p", "--prune", "-P", "--prune-tags", "--no-prune", "-n", "--no-tags",
            "-t", "--tags", "--no-recurse-submodules", "--recurse-submodules", "--no-write-fetch-head",
            "--write-fetch-head", "--update-shallow", "--unshallow", "--dry-run", "-u", "--update-head-ok",
            "--show-forced-updates", "--no-show-forced-updates", "-4", "--ipv4", "-6", "--ipv6", "--set-upstream",
            "--no-auto-maintenance", "--auto-maintenance", "--no-auto-gc", "--auto-gc", "--porcelain",
        ]
        switch verb {
        case "fetch":
            return (transferValues, fetchFlags)
        case "pull":
            let mergeValues: Set<String> = ["-s", "--strategy", "-X", "--strategy-option", "--cleanup"]
            let mergeFlags: Set<String> = [
                "-r", "--rebase", "--no-rebase", "--ff", "--no-ff", "--ff-only", "--squash", "--no-squash", "--commit",
                "--no-commit", "-e", "--edit", "--no-edit", "--autostash", "--no-autostash", "--stat", "--no-stat",
                "--verify-signatures", "--no-verify-signatures", "--signoff", "--no-signoff", "--log", "--no-log",
                "--allow-unrelated-histories", "--verify", "--no-verify",
            ]
            // Round 6j (review Y, Y6i-6): git's `pull` declares `-j`/`--jobs` with an OPTIONAL argument (PARSE_OPT_OPTARG), so
            // `pull -j origin <file>` has `origin` as the repository: for `pull` they take no separate value (`--jobs=n` is
            // still one argument).
            let jobs: Set<String> = ["-j", "--jobs"]
            return (
                transferValues.subtracting(jobs).union(mergeValues),
                fetchFlags.union(mergeFlags).union(jobs))
        case "clone":
            let values: Set<String> = [
                "-o", "--origin", "-b", "--branch", "-u", "--upload-pack", "--reference", "--reference-if-able",
                "--separate-git-dir", "--depth", "-c", "--config", "--template", "-j", "--jobs", "--server-option",
                "--shallow-since", "--shallow-exclude", "--filter", "--bundle-uri", "--ref-format", "--revision",
            ]
            let flags: Set<String> = [
                "-q", "--quiet", "-v", "--verbose", "--progress", "--no-progress", "--bare", "--mirror", "-n",
                "--no-checkout", "-l", "--local", "--no-local", "-s", "--shared", "--no-hardlinks", "--dissociate",
                "--single-branch", "--no-single-branch", "--no-tags", "--tags", "--recurse-submodules",
                "--no-recurse-submodules", "--shallow-submodules", "--no-shallow-submodules", "--remote-submodules",
                "--no-remote-submodules", "--also-filter-submodules", "--sparse", "--reject-shallow",
                "--no-reject-shallow", "-4", "--ipv4", "-6", "--ipv6",
            ]
            return (values, flags)
        case "ls-remote":
            let flags: Set<String> = [
                "-h", "--heads", "-b", "--branches", "-t", "--tags", "--refs", "-q", "--quiet", "--exit-code",
                "--get-url", "--symref",
            ]
            return (["-o", "--server-option", "--upload-pack", "--sort"], flags)
        default:
            return ([], [])
        }
    }
}

/// Argv arithmetic of the rule.
private enum HostGitArgv {
    /// The index of the verb, skipping the global options exactly as `GitCredentialPolicy.subcommand(of:)` does. Round 6d
    /// (review 10): an option is an argument whose first BYTE is `-` (a `-` followed by a combining mark is one cluster).
    static func verbIndex(of args: [String]) -> Int? {
        let takesValue: Set<String> = ["-c", "-C", "--git-dir", "--work-tree", "--namespace",
                                       "--exec-path", "--super-prefix", "--config-env"]
        var index = 0
        while index < args.count {
            guard HostPathBytes.startsWithDash(args[index]) else { return index }
            index += takesValue.contains { HostPathBytes.same($0, args[index]) } ? 2 : 1
        }
        return nil
    }

    /// The verb (the argument at `verbIndex`); nil when there is none. Round 6d: the rule reads the verb only this way, so
    /// it agrees with the index `prepare` cuts the argv at (`GitCredentialPolicy.subcommand(of:)` tests a leading `-` as a
    /// `Character`, which a combining mark after it hides).
    static func verb(of args: [String]) -> String? {
        verbIndex(of: args).map { args[$0] }
    }

    /// The arguments after the verb.
    static func rest(of args: [String]) -> [String] {
        guard let index = verbIndex(of: args) else { return [] }
        return Array(args[(index + 1)...])
    }

    static func beforeDoubleDash(_ rest: [String]) -> [String] {
        guard let index = rest.firstIndex(of: "--") else { return rest }
        return Array(rest[..<index])
    }

    static func positionals(_ rest: [String]) -> [String] {
        var result: [String] = []
        var afterDoubleDash = false
        for argument in rest {
            if afterDoubleDash || !HostPathBytes.startsWithDash(argument) || argument == "-" {
                result.append(argument)
            } else if argument == "--" {
                afterDoubleDash = true
            }
        }
        return result
    }

    static func firstPositional(_ rest: [String]) -> String? {
        positionals(rest).first
    }

    /// A form of `inertQueryVerbs` or `stagingVerbs`: its first word is the verb; a further word that starts with `-`
    /// must be among the arguments (before `--`), any other must be the subcommand (the first argument after the verb).
    static func matches(form: String, verb: String, rest: [String]) -> Bool {
        let words = form.split(separator: " ").map(String.init)
        guard words.first == verb else { return false }
        let before = beforeDoubleDash(rest)
        for word in words.dropFirst() {
            if word.hasPrefix("-") {
                guard before.contains(word) else { return false }
            } else {
                guard rest.first == word else { return false }
            }
        }
        return true
    }

    /// `-c key=value` pairs, and `-c key` for an entry with no value (H3-D88).
    static func configArguments(_ pairs: [(key: String, value: String?)]) -> [String] {
        pairs.flatMap { pair -> [String] in
            guard let value = pair.value else { return ["-c", pair.key] }
            return ["-c", "\(pair.key)=\(value)"]
        }
    }
}

/// Byte-level reading of argv words, config keys and environment names (round 6d, review 10): git cuts and compares
/// bytes, so nothing here works on `Character`s. A `=`, `/` or `-` followed by a combining mark, or preceded by a
/// prepended code point such as U+0600, is one grapheme cluster to Swift, so `hasPrefix`, `contains`, `firstIndex(of:)`
/// and `split` on `String` miss it where git sees it. Every prefix and separator here is ASCII, so a cut next to one is
/// always a scalar boundary of a valid string and the pieces stay valid UTF-8.
private enum ArgBytes {
    static let equals: UInt8 = 0x3D
    static let dot: UInt8 = 0x2E

    static func hasPrefix(_ text: String, _ prefix: String) -> Bool {
        text.utf8.starts(with: prefix.utf8)
    }

    static func hasSuffix(_ text: String, _ suffix: String) -> Bool {
        let bytes = Array(text.utf8)
        let tail = Array(suffix.utf8)
        return bytes.count >= tail.count && Array(bytes.suffix(tail.count)) == tail
    }

    /// The bytes after `prefix`, when `text` starts with it; nil otherwise.
    static func dropping(_ prefix: String, from text: String) -> String? {
        guard hasPrefix(text, prefix) else { return nil }
        return String(decoding: Array(text.utf8.dropFirst(prefix.utf8.count)), as: UTF8.self)
    }

    static func contains(_ text: String, byte: UInt8) -> Bool {
        text.utf8.contains(byte)
    }

    /// `needle`'s bytes somewhere in `text`'s.
    static func contains(_ text: String, _ needle: String) -> Bool {
        let bytes = Array(text.utf8)
        let wanted = Array(needle.utf8)
        guard !wanted.isEmpty else { return true }
        guard bytes.count >= wanted.count else { return false }
        return (0...(bytes.count - wanted.count)).contains { Array(bytes[$0..<($0 + wanted.count)]) == wanted }
    }

    /// `text` cut at its first `byte`: the part before, and the part after (nil when the byte does not occur).
    static func split(_ text: String, atFirst byte: UInt8) -> (head: String, tail: String?) {
        let bytes = Array(text.utf8)
        guard let index = bytes.firstIndex(of: byte) else { return (text, nil) }
        return (String(decoding: bytes[..<index], as: UTF8.self), String(decoding: bytes[(index + 1)...], as: UTF8.self))
    }

    /// The first word of `text`, cut at the first space or tab byte (git's `strcspn(cmd, " \t")` rule for a helper or
    /// filter command); with `skippingLeading`, leading spaces and tabs are dropped first.
    static func firstWord(_ text: String, skippingLeading: Bool = false) -> String {
        var bytes = Array(text.utf8)
        if skippingLeading { bytes = Array(bytes.drop { $0 == 0x20 || $0 == 0x09 }) }
        let end = bytes.firstIndex { $0 == 0x20 || $0 == 0x09 } ?? bytes.endIndex
        return String(decoding: bytes[..<end], as: UTF8.self)
    }

    /// ASCII lower case, as git's `tolower` folds a section or name; any other byte is kept (git refuses a key whose
    /// section or name is not ASCII).
    static func asciiLowercased(_ text: String) -> String {
        String(decoding: text.utf8.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }, as: UTF8.self)
    }
}
