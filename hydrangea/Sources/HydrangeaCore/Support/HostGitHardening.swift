import Foundation
import HydrangeaProtocol

#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif

#if canImport(os)
import os
#endif

/// Host-git lines (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, section 3.13): no paths, no values.
private let hostGitLog = Logger(subsystem: "com.nucleic", category: "hostgit")

/// The SDK's copy of the rule for starting host git (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, section 4.2). It
/// differs from the app's copy only as section 4.3 declares.
package enum HostGitHardening {
    /// The arguments `prepare` puts around the caller's own at most (h3-sdk-fix-4-p2, review 6 R6-7: the margin is
    /// derived here and enforced, not assumed). The rule's own part: `--no-pager` 1 (a `config` call, h3-sdk-fix-7), c1
    /// 2, d1 10, d2 8, d3 8 (29); the fixed pins a1 to a21 60 (`fixedPins`); row b 48 (24 events); row g at most 32 (16
    /// filters); the verb flags at most 4 (`diff`): 173. The caller's part is its leading options, at most
    /// `maxCallerLeadingArguments` (96), so a prefix never exceeds 269: a margin of 115 against 384. The caller's
    /// `GIT_CONFIG_COUNT` entries take no argument in the package (no row e) and are capped at `maxCallerConfigEntries`
    /// so that every one of them is checked.
    package static let maxPrefixCount = 384
    /// The caller's leading arguments (`-c <entry>`, `-C <dir>`, `--git-dir`, `--work-tree`) at most; more is refused.
    static let maxCallerLeadingArguments = 96
    /// The caller's `GIT_CONFIG_COUNT` entries at most; more (or a count that is not a number) is refused.
    static let maxCallerConfigEntries = 48
    /// h3-sdk-fix-5-q2 (the app's `HostGitHardening.filesRefFormatFlag`, round 6e): inserted after `init` and `clone`.
    static let filesRefFormatFlag = "--ref-format=files"
    /// The first git that knows `--ref-format` and `GIT_DEFAULT_REF_FORMAT` (the app's `refFormatOptionIntroduced`:
    /// present at v2.44.0, absent at v2.43.0; git makes reftable repositories from 2.45.0).
    static let refFormatOptionIntroduced = (major: 2, minor: 44, patch: 0)
    /// h3-sdk-fix-5-q2: inserted after `config` for an inert read (`prepare`); h3-sdk-fix-7 (C-2): always, as an inert
    /// read that asks for `--includes` is refused there (`isInertQuery` profiles such a read).
    static let noIncludesFlag = "--no-includes"
    /// h3-sdk-fix-6-r2 (h3-sdk-linux-1, "Linux node without a git identity"): the author and committer of every commit
    /// the package makes for its own bookkeeping, passed as the call's own environment (`GitRunner.run(_:in:env:)`, which
    /// `prepare` merges over the inherited one): the snapshotter's `identityEnv` (`HydrangeaSnapshotter.swift`), the same
    /// four values. Never the user's identity and never one git guesses from the machine: on a Linux node with no git
    /// identity and a host name without a domain git cannot guess one, and the follower's commits failed.
    package static let bookkeepingIdentity: [String: String] = [
        "GIT_AUTHOR_NAME": "Nucleic Hydrangea",
        "GIT_AUTHOR_EMAIL": "hydrangea@nucleic.local",
        "GIT_COMMITTER_NAME": "Nucleic Hydrangea",
        "GIT_COMMITTER_EMAIL": "hydrangea@nucleic.local",
    ]

    /// Whether `prepare` inserts `filesRefFormatFlag`: the host git's version, as the runner's cache probed it once per
    /// program (`HostGitSDKVersionCache`, `git version`, never in the hot path), is 2.44.0 or later. An unknown version
    /// gets no flag, as in the app: an older git would refuse the option, and before 2.45 git makes no reftable
    /// repository at all.
    static func insertsFilesRefFormat(gitVersion: String?) -> Bool {
        guard let version = parsedVersion(gitVersion) else { return false }
        let floor = refFormatOptionIntroduced
        return (version.major, version.minor, version.patch) >= (floor.major, floor.minor, floor.patch)
    }

    #if DEBUG
    /// Tests only (section 3.7): allows `file` for non-bundle sources while set. Task-local, never process-wide.
    @TaskLocal package static var testLocalTransport: Bool = false
    /// Tests only (seam T6, section 3.12.7): carries the repository's `filter.<d>.*` definitions into `S`.
    @TaskLocal package static var testCarriesRepositoryFilters: Bool = false
    /// Tests only (h3-sdk-fix-5-q2): also handed every `log` line written in the task. Task-local, never process-wide.
    @TaskLocal static var testLogSink: (@Sendable (String) -> Void)? = nil
    /// h3-sdk-fix-7: tests only; while set, the bound the runner gives a read without the profile instead of
    /// `unprofiledReadTimeout`. Task-local, never process-wide.
    @TaskLocal static var testUnprofiledReadTimeout: TimeInterval? = nil
    /// h3-sdk-fix-8 (S7-2): tests only; while set, the byte limit the runner gives each captured stream of a read
    /// without the profile and of a probe child instead of `capturedOutputLimit`. Task-local, never process-wide.
    @TaskLocal static var testCapturedOutputLimit: Int? = nil
    /// h3-sdk-fix-9 (S8-1): tests only; while set, the byte limit the runner gives each captured stream of every other
    /// call (profiled, unlocated, pass-through, streamed) that passes no limit of its own, instead of
    /// `defaultCapturedOutputLimit`. Task-local, never process-wide.
    @TaskLocal static var testDefaultCapturedOutputLimit: Int? = nil
    /// h3-sdk-fix-9 (S8-9): tests only; while set, the byte limit of `runRedirected`'s output file for a call that passes
    /// no limit of its own, instead of `redirectedOutputLimit`. Task-local, never process-wide.
    @TaskLocal static var testRedirectedOutputLimit: Int? = nil
    #endif

    /// githooks(5) at v2.56.0 (section 3.4); identical to the app's list.
    package static let hookEvents: [String] = [
        "applypatch-msg", "pre-applypatch", "post-applypatch", "pre-commit", "pre-merge-commit",
        "prepare-commit-msg", "commit-msg", "post-commit", "pre-rebase", "post-checkout", "post-merge",
        "pre-push", "pre-receive", "update", "proc-receive", "post-receive", "post-update",
        "reference-transaction", "push-to-checkout", "pre-auto-gc", "post-rewrite", "sendemail-validate",
        "fsmonitor-watchman", "post-index-change",
    ]

    /// Section 3.3.
    package static func verbClass(of args: [String]) -> HostGitSDKVerbClass {
        guard let index = verbIndex(of: args) else { return .hookFiring }
        let verb = args[index]
        let rest = Array(args[(index + 1)...])
        let positional = positionalArguments(rest)
        if ["clone", "fetch", "pull", "push", "ls-remote", "submodule"].contains(verb) { return .network }
        if verb == "remote", positional.first == "update" { return .network }
        // A read verb that is asked to run a conversion program is hook-firing (section 3.3, first table).
        if rest.contains(where: { $0 == "--textconv" || $0 == "--filters" || $0 == "--ext-diff" }) {
            return .hookFiring
        }
        switch verb {
        case "status", "diff", "diff-files", "diff-index", "diff-tree", "ls-files", "ls-tree", "rev-parse",
            "rev-list", "log", "show", "cat-file", "merge-base", "for-each-ref", "show-ref", "name-rev", "describe",
            "blame", "grep", "check-ignore", "check-attr", "count-objects", "var", "version", "interpret-trailers",
            "commit-tree":
            return .read
        case "symbolic-ref":
            let deletes = rest.contains { $0 == "-d" || $0 == "--delete" }
            return !deletes && positional.count <= 1 ? .read : .hookFiring
        case "config":
            return configIsReadForm(rest, allowingOtherSources: true) ? .read : .hookFiring
        case "remote":
            return remoteIsReadForm(rest) ? .read : .hookFiring
        case "worktree":
            return positional.first == "list" ? .read : .hookFiring
        case "branch":
            let listing: Set<String> = ["--list", "-l", "--show-current", "--contains", "--merged", "--no-merged"]
            return rest.contains { listing.contains(optionName($0)) } ? .read : .hookFiring
        case "tag":
            return rest.contains { $0 == "-l" || $0 == "--list" } ? .read : .hookFiring
        case "hash-object":
            return rest.contains("-w") ? .hookFiring : .read
        default:
            return .hookFiring
        }
    }

    /// The fixed pins as argv; identical to the app's (the parity test compares them).
    package static func fixedPins() -> [String] {
        let pairs: [String] = [
            "core.fsmonitor=false",                               // a1
            "core.hooksPath=\(hooksPathPin)",                     // a2
            "core.unsetEnvVars=PERL5LIB",                         // a3
            "diff.external=",                                     // a4
            "core.pager=cat",                                     // a5
            "core.editor=true", "sequence.editor=true",           // a6
            "core.askPass=",                                      // a7
            "core.alternateRefsCommand=", "core.gitProxy=",       // a8
            "log.showSignature=false", "merge.verifySignatures=false",  // a9
            "submodule.recurse=false", "fetch.recurseSubmodules=false",
            "push.recurseSubmodules=no",                          // a10
            "gc.auto=0", "maintenance.auto=false",                // a11
            "http.saveCookies=false", "http.cookieFile=",         // a12
            "color.ui=false",                                     // a13
            "alias.lfs=", "alias.remote-https=", "alias.remote-http=",  // a14, the fixed part
            "diff.submodule=short",                               // a15
            "status.submoduleSummary=false",                      // a16
            "diff.ignoreSubmodules=dirty",                        // a17
            "index.threads=1",                                    // a18 (review 4 SF1; the app's row, h3-c-fix-2)
            "fetch.writeCommitGraph=false",                       // a19 (round 4b, D6)
            "core.splitIndex=false",                              // a20 (round 5a, plan 3.14, H3-D66)
            // a21 (h3-sdk-fix-4-p2, review 6 R6-2, the app's a21): git records and replays conflict resolutions whenever
            // `rr-cache/` exists, the setting unset, and writes `thisimage`/`preimage` through a link INSIDE
            // `rr-cache/<id>` (only the folder itself is checked): a conflicting merge replaced an outside file with
            // agent-chosen lines (E1, 2.47.3). `is_rerere_enabled` returns 0 on an explicit false; `rerere.*` is never
            // carried either.
            "rerere.enabled=false",                               // a21
        ]
        return pairs.flatMap { ["-c", $0] }
    }

    /// Section 3.7: whether the call's source is a bundle file (h3-sdk-fix-3, the app's review 1 MF1). Only an ABSOLUTE
    /// source counts, whose last component is a regular file and not a link (`lstat`), and which lies, lexically and
    /// after `realpath`, outside the repository the call runs in: its work tree, its git directory, its common directory
    /// and, for a `.git` common directory, the main work tree above it. The package has no agent-writable roots (4.3);
    /// those directories are where an agent of that repository can plant a file, and every package bundle lives in a
    /// transfer staging folder outside them. A relative source (a remote's name, `refs/heads/x`) is never a bundle.
    ///
    /// h3-sdk-fix-10 (P10-3; the app's Y6h-2 rule, H3-D231): the source is found by `sourceArgument(verb:rest:)`, which
    /// answers only when every option before it is known exactly for the verb; any other dash argument (an
    /// abbreviation, a cluster, an unknown option) means no bundle. Before, one shared list of value options decided:
    /// `ls-remote -b origin <file>` and `fetch -u origin <file>` took `origin` for the option's value and read `<file>`
    /// as a bundle, so the call lost its `--upload-pack` pin and got `GIT_ALLOW_PROTOCOL=file`.
    ///
    /// h3-sdk-fix-10 (P10-10; the app's H3-D177 and H3-D232): on Darwin the containment is compared by
    /// `containmentKey` (letter case and normalisation folded, a leading `/System/Volumes/Data/<firmlinked entry>`
    /// rewritten to `/<entry>`), both sides, so a source inside the repository under its other firmlink spelling is no
    /// bundle. Other platforms compare bytes, as before.
    package static func isBundleSource(args: [String], cwd: String) -> Bool {
        guard let index = verbIndex(of: args) else { return false }
        let verb = args[index]
        guard ["fetch", "pull", "clone", "ls-remote"].contains(verb) else { return false }
        let rest = Array(args[(index + 1)...])
        guard let source = sourceArgument(verb: verb, rest: rest),
            !source.isEmpty, !containsBytes(source, "://"), isAbsolutePath(source),
            entryKind(source, followingLinks: false) == .regular, let resolved = canonicalPath(source)
        else { return false }
        let roots: [String]
        switch location(cwd: cwd, args: args) {
        case .failure: return false
        case .success(nil): roots = []
        case .success(let found?): roots = repositoryRoots(found)
        }
        let lexicalKey = containmentKey(standardized(source))
        let resolvedKey = containmentKey(resolved)
        return !roots.contains { root in
            let rootKey = containmentKey(root)
            return HydrangeaPathBytes.isInside(lexicalKey, rootKey) || HydrangeaPathBytes.isInside(resolvedKey, rootKey)
        }
    }

    /// h3-sdk-fix-10 (P10-10; the app's `HostPathBytes.firmlinkedEntries`, verbatim): the names below
    /// `/System/Volumes/Data` that macOS also shows at the top of the disk (the measured `/usr/share/firmlinks` of macOS
    /// 27.2), in the folded spelling `HydrangeaPathBytes.foldKey` gives (they are ASCII, so folding is plain lower
    /// case). A fixed list: a later macOS that adds a firmlink is a stated limit (L10-5).
    fileprivate static let firmlinkedEntries: [String] = [
        "appleinternal", "applications", "library", "users", "volumes", "cores", "opt", "pkg", "private", "usr/local",
        "system/library/caches", "system/library/assets", "system/library/preinstalledassets",
        "system/library/assetsv2", "system/library/preinstalledassetsv2", "system/library/speech",
        "system/library/coreservices/coretypes.bundle/contents/library", "usr/libexec/cups", "usr/share/snmp",
    ]

    /// h3-sdk-fix-10 (P10-10; the app's `HostPathBytes.containmentKey`, H3-D177/H3-D232): the key `isBundleSource`
    /// compares paths by. On Darwin: `HydrangeaPathBytes.foldKey(path)`, then a leading `/system/volumes/data/<entry>`
    /// (an entry of `firmlinkedEntries`, followed by `/` or the end) rewritten to `/<entry>`. `/Users/u/A` and
    /// `/System/Volumes/Data/Users/u/A` name one folder through a firmlink, not a link, so `realpath` keeps whichever
    /// spelling it was given; the APFS volume also folds letter case and normalisation. `foldKey` is wider than APFS
    /// (it also folds `ß`), which can only make more paths "inside" a root, that is, no bundle: the safe direction. On
    /// other platforms the path itself (bytes). Pure; no system call.
    fileprivate static func containmentKey(_ path: String) -> String {
        #if canImport(Darwin)
        let folded = HydrangeaPathBytes.foldKey(path)
        let bytes = Array(folded.utf8)
        let prefix = Array("/system/volumes/data".utf8)
        guard bytes.count > prefix.count, bytes.starts(with: prefix), bytes[prefix.count] == HydrangeaPathBytes.slash
        else { return folded }
        let rest = Array(bytes[prefix.count...])
        for entry in firmlinkedEntries {
            let wanted = [HydrangeaPathBytes.slash] + Array(entry.utf8)
            if rest.starts(with: wanted), rest.count == wanted.count || rest[wanted.count] == HydrangeaPathBytes.slash {
                return String(decoding: rest, as: UTF8.self)
            }
        }
        return folded
        #else
        return path
        #endif
    }

    /// Absolute entries only, minus any entry inside the work tree that contains `cwd` (the SDK has no trust snapshot,
    /// see 4.3), in order, without duplicates.
    package static func filteredSearchPath(_ path: String?, cwd: String) -> [String] {
        guard let path, !path.isEmpty else { return [] }
        let workTree = enclosingWorkTree(of: standardized(absolute(cwd, against: currentDirectory())))
        let canonicalWorkTree = workTree.flatMap { canonicalPath($0) }
        var seen = Set<HydrangeaPathBytes.PathKey>()
        var result: [String] = []
        // Cut at the separator BYTE (h3-sdk-fix-4-p2, review 10): a `:` after a Prepend code point is one cluster with
        // it, and git's `execvp` cuts the joined value at the byte.
        let separator = UInt8(ascii: searchPathSeparator == ";" ? ";" : ":")
        for component in path.utf8.split(separator: separator, omittingEmptySubsequences: true) {
            guard let entry = HydrangeaPathBytes.string(Array(component)), isAbsolutePath(entry) else { continue }
            let clean = standardized(entry)
            if let workTree, isInside(clean, workTree) { continue }
            if let canonicalWorkTree {
                if isInside(clean, canonicalWorkTree) { continue }
                if let resolved = canonicalPath(clean), isInside(resolved, canonicalWorkTree) { continue }
            }
            if seen.insert(HydrangeaPathBytes.PathKey(clean)).inserted { result.append(clean) }
        }
        return result
    }

    /// The structural location rule with the SDK's form of the link-free walk (section 3.5.3). Nil location: none needed
    /// or found.
    package static func location(cwd: String, args: [String]) -> Result<(workTree: String?, gitDirectory: String,
        commonDirectory: String)?, HostGitSDKRefusal>
    {
        let verbAt = verbIndex(of: args)
        // Step 2: calls that need no location.
        if let verbAt {
            let verb = args[verbAt]
            if ["clone", "init", "version"].contains(verb) { return .success(nil) }
            // `config --file|-f|--blob` reads or writes only the file or blob it names (review S10): no location, so
            // the builder's and the after-steps' own `config --file` calls are never profiled, wherever they run.
            if verb == "config", args[(verbAt + 1)...].contains(where: { argument in
                ["--file", "-f", "--blob"].contains(argument) || argument.hasPrefix("--file=")
                    || argument.hasPrefix("--blob=")
            }) {
                return .success(nil)
            }
            // h3-sdk-fix-10 (P10-3, H3-D231): the source by `sourceArgument`, which answers nil for an option it does not
            // know exactly for `ls-remote`; the call then walks its location (the conservative side).
            if verb == "ls-remote",
                let source = sourceArgument(verb: verb, rest: Array(args[(verbAt + 1)...])),
                source.utf8.contains(where: { $0 == 0x2F || $0 == 0x3A || $0 == 0x5C })
            {
                return .success(nil)
            }
        }
        // Step 1: the caller's own `-C`, `--git-dir` and `--work-tree` are checked, never trusted as given. Compared
        // as bytes (review 10): Swift's `==` takes two normal forms of a name as one, ext4 and git do not.
        let start = startDirectory(cwd: cwd, args: args)
        let given = givenGitDirectoryOptions(args, start: start)
        let walked = walk(from: given.workTree ?? start)
        guard given.gitDirectory != nil || given.workTree != nil else { return walked }
        guard case .success(let found) = walked else { return walked }
        guard let found else { return .failure(.pointerMismatch) }
        if let gitDirectory = given.gitDirectory,
            !HydrangeaPathBytes.same(canonicalPath(gitDirectory) ?? standardized(gitDirectory), found.gitDirectory)
        {
            return .failure(.pointerMismatch)
        }
        if let workTree = given.workTree {
            guard let foundWorkTree = found.workTree,
                HydrangeaPathBytes.same(canonicalPath(workTree) ?? standardized(workTree), foundWorkTree)
            else { return .failure(.pointerMismatch) }
        }
        return walked
    }

    /// `profileCommonDirectory` is the SDK's `S` (part R8) for a profiled call, nil for an inert query or no location.
    /// `requiredFilters` gives row g for staging verbs; `commonDirectory` (nil with no location) gives
    /// `GIT_OBJECT_DIRECTORY`, and an inert query gets `GIT_NO_LAZY_FETCH=1`.
    package static func prepare(
        args: [String], callerEnvironment: [String: String], inheritedEnvironment: [String: String],
        cwd: String, gitVersion: String?, profileCommonDirectory: String?, requiredFilters: [String],
        commonDirectory: String?
    ) -> Result<(arguments: [String], environment: [String: String]), HostGitSDKRefusal> {
        // Where the call runs (3.3): no location, an inert query in the plain location, or the profile.
        let profiled = commonDirectory != nil && profileCommonDirectory != nil
        let inert = commonDirectory != nil && profileCommonDirectory == nil

        // The location keys: the location is resolved again here, so a pointer that changed since the runner's check
        // refuses rather than runs (3.5.1).
        var gitDirectory: String?
        var workTree: String?
        if let commonDirectory {
            switch location(cwd: cwd, args: args) {
            case .failure(let refusal): return .failure(refusal)
            case .success(nil): return .failure(.pointerMismatch)
            case .success(let found?):
                guard HydrangeaPathBytes.same(found.commonDirectory, commonDirectory) else {
                    return .failure(.pointerMismatch)
                }
                gitDirectory = found.gitDirectory
                workTree = found.workTree
            }
        }

        let verbAt = verbIndex(of: args)
        let verb = verbAt.map { args[$0] }
        let rest = verbAt.map { Array(args[($0 + 1)...]) } ?? []
        let bundle = isBundleSource(args: args, cwd: cwd)

        // The fixed rows (a1 to a21, b) and their keys (h3-sdk-fix-3, the app's review 1 SF1).
        var fixed = fixedPins()
        if hookSwitchesPinned(gitVersion: gitVersion) {
            for event in hookEvents { fixed += ["-c", "hook.\(event).enabled=false"] }   // b
        }
        let fixedKeys = Set(pinnedPairKeys(fixed).map(normalizedKey))
        // A caller's config entry for a fixed key, or in `alias.*`, `include.*`, `includeIf.*` or `hook.*`, whether a
        // `GIT_CONFIG_COUNT` entry or a leading `-c`, is refused, as the app refuses it; so is any leading global option
        // other than `-c`, `-C`, `--git-dir` and `--work-tree`, and a `--git-dir` or `--work-tree` that does not name
        // this call's location.
        // h3-sdk-fix-4-p2 (review 6 R6-7): the caps `maxPrefixCount`'s margin rests on, enforced. Above
        // `maxCallerConfigEntries` the caller's entries are refused rather than read in part (git reads them all).
        if let count = callerEnvironment["GIT_CONFIG_COUNT"] {
            guard let entries = Int(count), entries >= 0, entries <= maxCallerConfigEntries else {
                return .failure(.verbRefusedInProfile)
            }
        }
        for key in configCountKeys(callerEnvironment) where refusedConfigKey(key, fixedKeys: fixedKeys) {
            return .failure(.verbRefusedInProfile)
        }
        let leading = Array(args[..<(verbAt ?? args.count)])
        guard leading.count <= maxCallerLeadingArguments else { return .failure(.verbRefusedInProfile) }
        if refusedLeadingOption(leading, fixedKeys: fixedKeys)
            || leadingLocationMismatch(leading, cwd: cwd, gitDirectory: gitDirectory, workTree: workTree)
        {
            return .failure(.verbRefusedInProfile)
        }
        // Review 1 MF2 (the app's table): git keeps the last occurrence of an option, so a caller's option that undoes an
        // inserted flag or overrides a pin is refused.
        if let verb, refusedUndoingOption(verb: verb, rest: rest) {
            return .failure(.verbRefusedInProfile)
        }
        // h3-d-fix-3 item 1, the package's form: `init` never runs over an existing repository.
        if verb == "init", let refusal = initRefusal(args: args, cwd: cwd) { return .failure(refusal) }
        // h3-sdk-fix-4-p2 (review 8 F1, the app's M16): git applies a `MERGE_AUTOSTASH` it finds (or a rebase's
        // `rebase-merge/autostash`, `rebase-apply/autostash`) through a `stash apply` it starts by itself, without the
        // flags this rule inserts (E2: `merge --ff-only --no-autostash` applied a planted one). Refused while one exists.
        // h3-sdk-fix-5-q2: also one named only in `packed-refs` (review sdk-2 A-1), the app's verb rule, and the app's
        // mapping of an unreadable look to a location refusal (`autostashFinding`); one log line, no path.
        if let verb, let gitDirectory, let commonDirectory, appliesAutostash(verb: verb, rest: rest),
            let found = autostashFinding(gitDirectory: gitDirectory, commonDirectory: commonDirectory)
        {
            log("hostgit.refused runner=sdk repo=\(repositoryHash(commonDirectory)) verb=\(verb) "
                + "code=autostash-\(found.code)", notice: true)
            return .failure(found.refusal)
        }
        // h3-sdk-fix-7 (C-2, review sdk-3 S5-2): an inert `config` read never asks for the repository's includes. The
        // runner profiles such a read (`isInertQuery`), so this refuses only a direct caller that passed it as inert.
        if inert, verb == "config", rest.contains("--includes") { return .failure(.verbRefusedInProfile) }

        // PATH: the filtered search path (3.4); the caller's PATH is the runner's search path when it gave one.
        let searchPath = callerEnvironment["PATH"] ?? inheritedEnvironment["PATH"]
        let filteredPath = filteredSearchPath(searchPath, cwd: cwd)

        // The variable rows first (the app's order since review 1 SF1), then the caller's leading options, then every
        // fixed pin, then row g, then the verb: nothing a caller passes beats a fixed pin.
        var pins: [String] = ["-c", "credential.helper="]   // c1; the SDK has no user helpers (c2), 4.3
        pins += [   // d1: git's default programs, resolved on the filtered PATH
            "-c", "gpg.program=\(locate("gpg", in: filteredPath) ?? "")",
            "-c", "gpg.openpgp.program=\(locate("gpg", in: filteredPath) ?? "")",
            "-c", "gpg.x509.program=\(locate("gpgsm", in: filteredPath) ?? "")",
            "-c", "gpg.ssh.program=\(locate("ssh-keygen", in: filteredPath) ?? "")",
            "-c", "gpg.ssh.defaultKeyCommand=",
        ]
        pins += [   // d2: signing off
            "-c", "commit.gpgSign=false", "-c", "tag.gpgSign=false", "-c", "gpg.format=openpgp",
            "-c", "user.signingKey=",
        ]
        pins += [   // d3: no LFS driver in the SDK
            "-c", "filter.lfs.clean=", "-c", "filter.lfs.smudge=", "-c", "filter.lfs.process=",
            "-c", "filter.lfs.required=false",
        ]
        pins += leading
        pins += fixed
        // Row g: only for a profiled call whose verb stages or checks out. `stagingVerbs` is read only when there is a
        // marker to emit.
        if profiled, !requiredFilters.isEmpty, verbAt != nil, isStagingCall(args) {
            guard requiredFilters.count <= 16 else { return .failure(.profileUnavailable) }
            for name in requiredFilters {
                // A name that cannot be one `-c` key (an `=` or a line break) is not passed half-way (the app's guard).
                guard !name.isEmpty, !name.contains("="),
                    !name.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" })
                else { return .failure(.profileUnavailable) }
                pins += ["-c", "filter.\(name).required=true"]
            }
        }

        // The final argv (3.1 step 6): the prefix above, the verb, the inserted verb flags, the rest of the caller's
        // arguments (a sub-command's own flags after the sub-command: `stash --quiet apply` would be a `stash push`).
        // With no verb every argument is a leading option, already placed.
        // h3-sdk-fix-7 (B-9; the app's 6g decision 3): every `config` call starts `git --no-pager`. git's
        // `--list`/`--get-all`/`--get-regexp`/`--get-urlmatch` set up the pager, which reads the pager setting through the
        // early config WITH the repository's includes, before `--no-includes` takes effect: a FIFO the repository's config
        // includes would hold the call. Inert, profiled or with no location alike (one rule; harmless for writes and
        // `--file` listings). A caller cannot pass it itself (`refusedLeadingOption`). The other early read with
        // includes, trace2's listing of config parameters, is switched off in the environment of an inert call
        // (`trace2Disabled`, h3-sdk-fix-8), since neither `--no-pager` nor `--no-includes` reaches it.
        var arguments: [String] = (verb == "config" ? ["--no-pager"] : []) + pins
        if let verbAt, let verb {
            arguments.append(verb)
            // h3-sdk-fix-5-q2 (the app's round 6e, review A2-6): a new repository is never reftable, whatever the user's
            // `init.defaultRefFormat` says (`GIT_DEFAULT_REF_FORMAT` is in `absentKeys`): a reftable one would be refused
            // right after (`.reftable`). Every `init` and `clone` (the package has no agent-writable roots; it issues no
            // `clone`), only where the host git knows the option (`insertsFilesRefFormat`). A caller's own other value
            // and `--no-ref-format` were refused above (`refFormat`).
            if verb == "init" || verb == "clone", insertsFilesRefFormat(gitVersion: gitVersion) {
                arguments.append(filesRefFormatFlag)
            }
            // h3-sdk-fix-5-q2 (the app's round 6e item 5 and its resolver round): an inert `config` read runs in the
            // plain location, where git follows the repository's own `include.path`/`includeIf`, which can name a file
            // in another, agent-writable folder or another repository's config (`config --get remote.origin.url` then
            // printed that repository's URL: E5, 2.47.3). `--no-includes` (a legacy-mode option; the inert forms are the
            // legacy read actions only, `configIsReadForm`) keeps the read to the files git lists by scope.
            // h3-sdk-fix-7 (C-2): always inserted. git takes the last of `--includes`/`--no-includes` (plan F4), so a
            // caller's `--includes` after it would undo it: an inert read holding `--includes` was refused above, and the
            // runner profiles a read that asks for includes (`isInertQuery`; the profile's config holds no repository
            // include). The builder's listing of the user's files asks for `--includes` but never comes through here.
            if inert, verb == "config" {
                arguments.append(noIncludesFlag)
            }
            arguments += verbFlags(verb: verb, rest: rest, bundle: bundle)
            let afterSubcommand = subcommandFlags(verb: verb, rest: rest)
            if afterSubcommand.isEmpty {
                arguments += rest
            } else {
                arguments.append(args[verbAt + 1])
                arguments += afterSubcommand
                arguments += args[(verbAt + 2)...]
            }
        }

        // The environment (3.6.4).
        var environment = inheritedEnvironment
        for key in environment.keys where removedFromInherited(key) { environment[key] = nil }
        var allowed = bundle && ["fetch", "clone", "ls-remote"].contains(verb ?? "") ? "file" : ""
        #if DEBUG
        if allowed.isEmpty,
            testLocalTransport || callerEnvironment[testLocalTransportEnvironmentKey] == "1"
        {
            allowed = "file"
        }
        #endif
        var locked: [String: String] = [
            "PATH": filteredPath.joined(separator: String(searchPathSeparator)),
            "GIT_ALLOW_PROTOCOL": allowed,
            "GIT_PAGER": "cat",
            "GIT_EDITOR": "true",
            "GIT_SEQUENCE_EDITOR": "true",
            "GIT_ASKPASS": "",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_OPTIONAL_LOCKS": "0",
        ]
        if let gitDirectory { locked["GIT_DIR"] = gitDirectory }
        if let commonDirectory {
            locked["GIT_COMMON_DIR"] = profiled ? profileCommonDirectory : commonDirectory
        }
        if let workTree { locked["GIT_WORK_TREE"] = workTree }
        // h3-sdk-fix-4-p2 (the app's int-4a P1): a bare location. With `GIT_COMMON_DIR` set git never applies
        // `core.bare` (`check_repository_format_gently` skips it when a common directory is given) and takes the
        // working directory, the git directory itself, as an implicit work tree (E3). `git --bare` sets this switch for
        // the same reason. Locked: a caller cannot loosen it.
        if commonDirectory != nil, workTree == nil { locked["GIT_IMPLICIT_WORK_TREE"] = "0" }
        if inert { locked["GIT_NO_LAZY_FETCH"] = "1" }
        // h3-sdk-fix-8 (S7-4; the app's Y6g-5, H3-D168): an inert call keeps the user's system and global files and the
        // inherited environment, where a trace2 target together with `trace2.configParams` (or
        // `GIT_TRACE2_CONFIG_PARAMS`) makes git read the repository's config WITH its includes before the verb runs
        // (`trace2_cmd_list_config` → `read_early_config`): `--no-pager`, `--no-includes` and `--global` do not stop it.
        // The three targets set to `0` (a non-empty value beats a `trace2.*Target` setting; `0` turns the target off;
        // an empty value would not override the setting) leave trace2 off, so that read never happens. Locked: a
        // caller's own values are overwritten below. Profiled calls read the package's `S` and keep the user's trace2.
        // The user's loss: no trace2 output for the package's reads without the profile.
        // h3-sdk-fix-10 (P10-7; the app's 6i X2, H3-D233): a call with NO location gets the same lock. It runs with no
        // repository to read, but a `clone` or `init` into a folder, or any other no-location call, reads the user's
        // files and the inherited environment the same way; the package has no exempt repository, so always.
        if inert || commonDirectory == nil {
            for (key, value) in trace2Disabled { locked[key] = value }
        }
        // h3-sdk-fix-10 (P10-9b; the app's H3-D168, audit AU-4): git's advice lines ("hint: ... use \"git ...\"") put git
        // commands into the texts that quote git's stderr, and a repository's content can shape what git echoes there.
        // git 2.46 and later print none with the variable at `0` (git(1) `GIT_ADVICE`); older git ignores it and keeps
        // its hints (stated, L10-11). Locked for every call, located or not, over the caller's value; the package has no
        // exempt repository.
        locked["GIT_ADVICE"] = "0"
        // h3-sdk-fix-6-r2 (review sdk-3 F-3, the app's RB-3): replace refs are never read on a repository. A planted
        // `refs/replace/<id>` made the follower's `merge --ff-only` check out the replacement's files with `git status`
        // showing nothing (E, 2.47.3). git switches them off when the variable is set at all, whatever its value, and over
        // `core.useReplaceRefs = true` (E); it covers `merge`, `read-tree`, `cat-file`, `ls-tree`, `diff-tree`, `log`,
        // `rev-parse` (`<id>^{tree}`) and `commit-tree` (a `<rev>` it resolves) for a replaced commit, tree or blob (E).
        // Not grafts (`info/grafts`) and not a `shallow` file: separate mechanisms the variable leaves alone (E). Locked: a
        // caller cannot unset it (no value means "set"; a caller's own value is overwritten below).
        if commonDirectory != nil { locked["GIT_NO_REPLACE_OBJECTS"] = "1" }
        // A caller's own object directory wins, as its `GIT_INDEX_FILE` does (the snapshotter's compaction); the
        // inherited one was removed above (supervisor's decision on 3.6.4).
        if let commonDirectory, callerEnvironment["GIT_OBJECT_DIRECTORY"] == nil {
            locked["GIT_OBJECT_DIRECTORY"] = commonDirectory + "/objects"
        }
        // Locked for a profiled and a no-location call, as the app locks them (review S6); an inert query keeps the
        // user's files and the caller's own values.
        if profiled, let profileCommonDirectory {
            locked["GIT_CONFIG_NOSYSTEM"] = "1"
            locked["GIT_CONFIG_GLOBAL"] = profileCommonDirectory + "/global"
        } else if commonDirectory == nil {
            locked["GIT_CONFIG_NOSYSTEM"] = "1"
            locked["GIT_CONFIG_GLOBAL"] = nullDevice
        }
        // GIT_SSH_COMMAND: the caller's (merged below), else the inherited value, else the inherited GIT_SSH quoted,
        // else `ssh` on the filtered PATH. The SDK allows no network transport, so this is a second line only.
        if inheritedEnvironment["GIT_SSH_COMMAND"] == nil {
            if let ssh = inheritedEnvironment["GIT_SSH"], !ssh.isEmpty {
                environment["GIT_SSH_COMMAND"] = shellQuoted(ssh)
            } else if let ssh = locate("ssh", in: filteredPath) {
                environment["GIT_SSH_COMMAND"] = shellQuoted(ssh)
            }
        }
        for (key, value) in locked { environment[key] = value }
        for (key, value) in callerEnvironment { environment[key] = value }
        // The locked keys again, so no caller can loosen them.
        for (key, value) in locked { environment[key] = value }
        for key in ["GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE"] where locked[key] == nil {
            environment[key] = nil
        }
        // Absent whoever set them (h3-c-fix-2 item 3, the app's `absentKeys` and `GIT_TEST_*`); `GIT_OBJECT_DIRECTORY` too
        // for a call with no location. `GIT_ALTERNATE_OBJECT_DIRECTORIES` (review MF4): absent, except the one value the
        // package passes on purpose (the snapshotter's compaction indexes packs into a scratch object directory backed by
        // the repository's own objects): exactly `<C>/objects` of this call's checked location, which git reads anyway.
        let ownAlternate = callerEnvironment["GIT_ALTERNATE_OBJECT_DIRECTORIES"].flatMap { value -> String? in
            guard let commonDirectory, value == commonDirectory + "/objects" else { return nil }
            return value
        }
        for key in absentKeys { environment[key] = nil }
        for key in environment.keys where key.hasPrefix("GIT_TEST_") { environment[key] = nil }
        if commonDirectory == nil { environment["GIT_OBJECT_DIRECTORY"] = nil }
        if let ownAlternate { environment["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = ownAlternate }
        return .success((arguments, environment))
    }

    /// True when the resolved file name is `git` or `git.exe`; anything else is passed through (section 3.1 step 2).
    package static func isGit(resolvedPath: String) -> Bool {
        let name = lastComponent(of: resolvedPath)
        return name == "git" || name.lowercased() == "git.exe"
    }
}

// MARK: - Private helpers of the SDK's rule

extension HostGitHardening {
    /// Section 3.7: a call's own environment may enable `file` for that one call (`DEBUG` only).
    fileprivate static let testLocalTransportEnvironmentKey = "HYDRANGEA_HOSTGIT_TEST_LOCAL_TRANSPORT"

    #if os(Windows)
    fileprivate static let searchPathSeparator: Character = ";"
    fileprivate static let nullDevice = "NUL"
    #else
    fileprivate static let searchPathSeparator: Character = ":"
    fileprivate static let nullDevice = "/dev/null"
    #endif

    /// Pin a2: `/dev/null` on POSIX; on Windows an app-owned empty directory (H3-D10).
    fileprivate static var hooksPathPin: String {
        #if os(Windows)
        return HostGitSDKVersionCache.emptyDirectoryPath
        #else
        return "/dev/null"
        #endif
    }

    /// git's global options that take the next argument as their value.
    fileprivate static let globalOptionsWithValue: Set<String> = [
        "-c", "-C", "--git-dir", "--work-tree", "--namespace", "--super-prefix", "--config-env", "--attr-source",
    ]

    /// Options of `clone`, `fetch` and `ls-remote` that take the next argument as their value, so the source is found.
    /// No longer used for the source (h3-sdk-fix-10, P10-3: `sourceArgument` and `sourceOptions(verb:)` decide); kept in
    /// place, not deleted.
    fileprivate static let sourceOptionsWithValue: Set<String> = [
        "-o", "-b", "-u", "-c", "-j", "--origin", "--branch", "--upload-pack", "--template", "--reference",
        "--reference-if-able", "--separate-git-dir", "--depth", "--deepen", "--shallow-since", "--shallow-exclude",
        "--config", "--server-option", "--jobs", "--filter", "--bundle-uri", "--negotiation-tip", "--refmap",
        "--recurse-submodules-default", "--submodule-prefix", "--sort",
    ]

    /// The arguments that are not options (and not an option's value), up to and after `--`.
    fileprivate static func positionalArguments(_ rest: [String], valued: Set<String> = []) -> [String] {
        var result: [String] = []
        var index = 0
        var optionsEnded = false
        while index < rest.count {
            let argument = rest[index]
            if !optionsEnded {
                if argument == "--" {
                    optionsEnded = true
                    index += 1
                    continue
                }
                if valued.contains(argument) {
                    index += 2
                    continue
                }
                if argument.hasPrefix("-"), argument != "-" {
                    index += 1
                    continue
                }
            }
            result.append(argument)
            index += 1
        }
        return result
    }

    /// h3-sdk-fix-10 (P10-3; the app's `sourceArgument`, Y6h-2, H3-D231): the source of a fetch, pull, clone or
    /// ls-remote: its first positional argument. A classification that LOOSENS (a bundle source gets `file` and no
    /// `--upload-pack` pin; an `ls-remote` of a URL or path needs no location) loosens only when every option before the
    /// source is known exactly FOR THIS VERB. `--end-of-options` or `--` makes the next argument the source; an exact
    /// member of the verb's value options skips its value (`--x=v` of a long one is one argument); an exact member of
    /// the verb's boolean options is one argument; ANY other argument starting with `-` (an abbreviation, a cluster, an
    /// option not listed in `sourceOptions`) answers nil: no bundle, and for `location` "walk the location". The lists
    /// are git 2.56's documented options.
    fileprivate static func sourceArgument(verb: String, rest: [String]) -> String? {
        let (takesValue, flags) = sourceOptions(verb: verb)
        var index = 0
        while index < rest.count {
            let argument = rest[index]
            if argument == "--" || argument == "--end-of-options" {
                return index + 1 < rest.count ? rest[index + 1] : nil
            }
            if !HydrangeaPathBytes.startsWithDash(argument) || argument == "-" { return argument }
            if takesValue.contains(argument) {
                index += 2
                continue
            }
            if flags.contains(argument) {
                index += 1
                continue
            }
            // `--name=value`: cut at the first `=` BYTE; the name must be an exact member of either list.
            let bytes = Array(argument.utf8)
            if bytes.starts(with: Array("--".utf8)), let equals = bytes.firstIndex(of: 0x3D) {
                let name = String(decoding: bytes[..<equals], as: UTF8.self)
                if takesValue.contains(name) || flags.contains(name) {
                    index += 1
                    continue
                }
            }
            return nil
        }
        return nil
    }

    /// h3-sdk-fix-10 (P10-3; the app's `sourceOptions(verb:)`, Y6h-2, lists verbatim): `sourceArgument`'s exact option
    /// lists for `verb`: the options that take a separate value, and the options that take none (a long one of either
    /// list may also come as `--x=v`). Empty for any other verb.
    fileprivate static func sourceOptions(verb: String) -> (takesValue: Set<String>, flags: Set<String>) {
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
            // git's `pull` declares `-j`/`--jobs` with an OPTIONAL argument (PARSE_OPT_OPTARG), so `pull -j origin <file>`
            // has `origin` as the repository: for `pull` they take no separate value (`--jobs=n` is still one argument).
            let jobs: Set<String> = ["-j", "--jobs"]
            return (
                transferValues.subtracting(jobs).union(mergeValues),
                fetchFlags.union(mergeFlags).union(jobs)
            )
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

    fileprivate static func optionName(_ argument: String) -> String {
        guard argument.hasPrefix("--"), let equals = argument.firstIndex(of: "=") else { return argument }
        return String(argument[..<equals])
    }

    /// h3-sdk-fix-8 (S7-5; the app's Y6g-4 rule and minimum): whether git's option parser can read `argument` as the
    /// long option `option` (given with its `--`) with no attached value: the option itself, or an abbreviation of at
    /// least three bytes (`--` and one letter) that is a byte prefix of it, with no `=`. git 2.39 to 2.47 take any unique
    /// prefix (`--r` and `--re` are `--reason` for `worktree add` there). Over-inclusive on purpose: where a prefix is
    /// ambiguous for the verb (2.48 and later for `--r`), git refuses the call itself, so counting it costs nothing.
    static func spellsLongOption(_ argument: String, _ option: String) -> Bool {
        let bytes = Array(argument.utf8)
        guard bytes.count >= 3, bytes[0] == 0x2D, bytes[1] == 0x2D, !bytes.contains(0x3D) else { return false }
        return Array(option.utf8).starts(with: bytes)
    }

    /// h3-sdk-fix-8 (S7-5): `--no-<name>` as git's parser reads a negated long option: `--no-` and at least one byte that
    /// is a byte prefix of `name` (given without `--`), with no `=`.
    fileprivate static func spellsNegatedLongOption(_ argument: String, _ name: String) -> Bool {
        let bytes = Array(argument.utf8)
        let prefix = Array("--no-".utf8)
        guard bytes.count > prefix.count, bytes.starts(with: prefix), !bytes.contains(0x3D) else { return false }
        return Array(name.utf8).starts(with: bytes[prefix.count...])
    }

    /// h3-sdk-fix-8 (S7-5): a short option cluster (`-x`, `-mu`: one `-`, then letters) that holds `letter`.
    /// Over-inclusive where a letter of the cluster is another option's attached value.
    fileprivate static func shortClusterHolds(_ argument: String, _ letter: Character) -> Bool {
        let bytes = Array(argument.utf8)
        guard bytes.count >= 2, bytes[0] == 0x2D, bytes[1] != 0x2D, let wanted = letter.asciiValue else { return false }
        return bytes.dropFirst().contains(wanted)
    }

    /// The app's `configIsReadForm` (`Sources/NucleicCore/Git/HostGitHardening.swift`), verbatim (review S5): exactly
    /// one of `--get`, `--get-all`, `--get-regexp`, `--get-urlmatch`, `--list`/`-l`, or a single key with no value; none
    /// of `--edit`/`-e`; and, for the inert list (`allowingOtherSources` false), none of `--blob` or `--file`/`-f`. Any
    /// option not known to be harmless makes it not a read form.
    fileprivate static func configIsReadForm(_ rest: [String], allowingOtherSources: Bool) -> Bool {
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
            if afterDoubleDash || !argument.hasPrefix("-") || argument == "-" {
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
            } else if argument.hasPrefix("--blob=") || argument.hasPrefix("--file=") {
                guard allowingOtherSources else { return false }
            } else if argument == "--type" || argument == "--default" {
                guard index < rest.count else { return false }
                index += 1
            } else if argument.hasPrefix("--type=") || argument.hasPrefix("--default=") || harmless.contains(argument) {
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

    /// The app's `remoteIsReadForm`, verbatim: `remote` with no subcommand (only `-v`/`--verbose`), or `get-url`.
    fileprivate static func remoteIsReadForm(_ rest: [String]) -> Bool {
        for argument in rest {
            if argument == "-v" || argument == "--verbose" { continue }
            if argument.hasPrefix("-") { return false }
            return argument == "get-url"
        }
        return true
    }

    /// The app's `revParseIsInert`, verbatim: every argument one of the fifteen forms (`--git-path` takes the next).
    fileprivate static func revParseIsInert(_ rest: [String]) -> Bool {
        var index = 0
        while index < rest.count {
            let argument = rest[index]
            if argument == "--git-path" {
                guard index + 1 < rest.count else { return false }
                index += 2
                continue
            }
            if argument.hasPrefix("--path-format=") {
                guard ["--path-format=absolute", "--path-format=relative"].contains(argument) else { return false }
            } else if argument.hasPrefix("--show-object-format=") {
                let value = argument.dropFirst("--show-object-format=".count)
                guard ["storage", "input", "output"].contains(String(value)) else { return false }
            } else {
                guard argument != "--path-format", HostGitSDKProfile.inertRevParseArguments.contains(argument) else {
                    return false
                }
            }
            index += 1
        }
        return true
    }

    /// The app's `HostGitArgv.matches(form:verb:rest:)`: a form's first word is the verb; a further word that starts
    /// with `-` must be among the arguments before `--`, any other must be the first argument after the verb.
    fileprivate static func matches(form: String, verb: String, rest: [String]) -> Bool {
        let words = form.split(separator: " ").map(String.init)
        guard words.first == verb else { return false }
        let before = rest.firstIndex(of: "--").map { Array(rest[..<$0]) } ?? rest
        for word in words.dropFirst() {
            if word.hasPrefix("-") {
                guard before.contains(word) else { return false }
            } else {
                guard rest.first == word else { return false }
            }
        }
        return true
    }

    /// Row g's verbs (3.6.1): an entry of R8's `stagingVerbs` is a verb, or a verb with the flags that make it stage.
    /// h3-sdk-fix-8 (S7-5): a flag as git reads it: `apply --ind` is `--index`, `update-index --ad` is `--add`
    /// (`spellsLongOption`), `read-tree -mu` holds `-u` (`shortClusterHolds`); this decides row g and the refusal of a
    /// staging verb when the profile's staging is unavailable.
    fileprivate static func isStagingCall(_ args: [String]) -> Bool {
        guard let index = verbIndex(of: args) else { return false }
        let verb = args[index]
        let rest = Array(args[(index + 1)...])
        func given(_ word: String) -> Bool {
            if rest.contains(word) { return true }
            if word.hasPrefix("--") { return rest.contains { spellsLongOption($0, word) } }
            if word.hasPrefix("-"), word.count == 2, let letter = word.last {
                return rest.contains { shortClusterHolds($0, letter) }
            }
            return false
        }
        for entry in HostGitSDKProfile.stagingVerbs + stagingFormsBeyondTheSharedList {
            let words = entry.split(separator: " ").map(String.init)
            guard words.first == verb else { continue }
            if words.dropFirst().allSatisfy(given) { return true }
        }
        if verb == "update-index", updateIndexStagesAPath(rest) { return true }
        return false
    }

    /// h3-sdk-fix-9 (S8-12): forms that stage or check out and that R8's `stagingVerbs` (`HostGitSDKProfile`, shared in
    /// meaning with the app) does not name, read by `isStagingCall` in the list's own format:
    /// - `apply -3` / `--3way`: implies `--index` (git: "unless `--cached` is used"), so it writes the index and the
    ///   work tree; `-3` is also counted inside a short cluster (`-R3`; `-p3`/`-C3` too: over-inclusive only).
    /// - `apply --cached`: writes the index (no work tree).
    /// - `checkout-index`: writes work tree files through the smudge filter (every form).
    /// - `pull`: merges or rebases into the work tree and the index (every form).
    /// - `bisect` (h3-sdk-fix-10, R9-6/TW-Y6i-7; the app's round 6j): `bisect start <bad> <good>`, `good`, `bad`, `skip`
    ///   and `reset` check out through the smudge filter (every form: `bisect run` is refused by the profile anyway).
    /// - `sparse-checkout` (h3-sdk-fix-10, R9-6, H3-D239): `set`, `add`, `reapply`, `disable` and `init` re-check out the
    ///   work tree through the smudge filter (every form; `list` is counted too: over-inclusive only).
    /// `update-index` with a path is decided by `updateIndexStagesAPath`. Over-inclusion only adds row g's checks and
    /// the refusal of such a call while the profile's staging is unavailable; the package itself sends none of these.
    fileprivate static let stagingFormsBeyondTheSharedList = [
        "apply --3way", "apply -3", "apply --cached", "checkout-index", "pull", "sparse-checkout", "bisect",
    ]

    /// h3-sdk-fix-9 (S8-12): whether an `update-index` call (arguments after the verb) hashes a work tree file into the
    /// index, which runs the clean filter: any path operand (before or after `--`), `--stdin` (paths from standard
    /// input) or `--again`/`-g` (the paths whose index entry differs from `HEAD`), as git abbreviates or clusters them.
    /// `--add` is the shared list's own form. An option's separate value (`--cacheinfo <mode> <sha1>
    /// <path>`'s old form, `--index-version <n>`) reads as a path: over-inclusive only. `--refresh` and `--really-refresh`
    /// with no path stay reads (they compare, they store no object).
    ///
    /// h3-sdk-fix-10 (P10-2; the app's round 6i, Y6h-3): `--force-remove` (by its exact spelling; it only removes entries)
    /// is read IN ORDER, as git applies it: it holds for the paths after it, until an argument of at least 6 bytes that is
    /// a byte prefix of `--no-force-remove` clears it. A path (before or after `--`), `--stdin`, `--again` or `-g` met
    /// while it does not hold is staging. Before, any `--force-remove` anywhere made the whole call not staging
    /// (`update-index f --force-remove`, `--force-remove --no-force-remove f`). An abbreviation of `--force-remove`
    /// does not set it (the safe direction).
    fileprivate static func updateIndexStagesAPath(_ rest: [String]) -> Bool {
        var forceRemove = false
        var optionsEnded = false
        let clearing = Array("--no-force-remove".utf8)
        for argument in rest {
            if optionsEnded {
                if !forceRemove { return true }
                continue
            }
            if argument == "--" {
                optionsEnded = true
                continue
            }
            if argument == "--force-remove" {
                forceRemove = true
                continue
            }
            let bytes = Array(argument.utf8)
            if bytes.count >= 6, clearing.starts(with: bytes) {
                forceRemove = false
                continue
            }
            if !argument.hasPrefix("-") || argument == "-" {
                if !forceRemove { return true }
                continue
            }
            if spellsLongOption(argument, "--stdin") || spellsLongOption(argument, "--again")
                || shortClusterHolds(argument, "g")
            {
                if !forceRemove { return true }
            }
        }
        return false
    }

    /// Section 3.6.2, identical to the app's `verbFlags` (h3-sdk-fix-3): the bundle forms keep the recursion flag
    /// (review 1 MF1); `fetch` never writes `FETCH_HEAD` (git opens it by name and follows a link there; no package
    /// caller reads it, git 2.29 and later); `checkout` and `switch` get `--quiet` (review 1 MF3: their listing of local
    /// changes starts `git status` inside a populated submodule whose `.gitmodules` says `ignore = none`); `pull`, a
    /// starting `rebase` and a starting `merge` get `--no-autostash` (h3-c-fix-2 item 1).
    fileprivate static func verbFlags(verb: String, rest: [String], bundle: Bool) -> [String] {
        let noExternalPrograms = ["--no-ext-diff", "--no-textconv", "--no-color"]
        switch verb {
        case "diff":
            let noIndex = beforeDoubleDash(rest).contains("--no-index")
            return noExternalPrograms + (noIndex ? [] : ["--ignore-submodules=dirty"])
        case "log", "show":
            return noExternalPrograms
        case "blame":
            return ["--no-textconv"]
        case "status", "diff-index", "diff-files":
            return ["--ignore-submodules=dirty"]
        case "fetch":
            return (bundle ? [] : ["--upload-pack=git-upload-pack"]) + ["--no-recurse-submodules", "--no-write-fetch-head"]
        case "pull":
            return (bundle ? [] : ["--upload-pack=git-upload-pack"]) + ["--no-recurse-submodules", "--no-autostash"]
        case "ls-remote", "clone":
            return bundle ? [] : ["--upload-pack=git-upload-pack"]
        case "checkout", "switch":
            return ["--quiet"]
        case "push":
            return ["--receive-pack=git-receive-pack", "--no-recurse-submodules"]
        case "rebase":
            return startsOperation(rest, actions: rebaseActions) ? ["--no-autostash"] : []
        case "merge":
            return startsOperation(rest, actions: mergeActions) ? ["--no-autostash"] : []
        case "update-ref":
            // h3-sdk-fix-6-r2 (review sdk-3 F-2): the refs a `--stdin` transaction names are not in the arguments, so
            // step 5b cannot look at them (`updateRefNames`); `--no-deref` on the command line applies to every update of
            // the transaction (E, 2.47.3), so none follows a symbolic ref to another. The argument forms are checked by
            // name instead, and their callers pass `--no-deref` themselves.
            return beforeDoubleDash(rest).contains("--stdin") ? ["--no-deref"] : []
        default:
            return []
        }
    }

    /// The app's `subcommandFlags`: `stash apply|pop --quiet` (after the sub-command); no package caller runs `stash`.
    fileprivate static func subcommandFlags(verb: String, rest: [String]) -> [String] {
        guard verb == "stash", let subcommand = rest.first, subcommand == "apply" || subcommand == "pop" else { return [] }
        return ["--quiet"]
    }

    fileprivate static let rebaseActions: Set<String> = [
        "--continue", "--abort", "--skip", "--quit", "--edit-todo", "--show-current-patch",
    ]
    fileprivate static let mergeActions: Set<String> = ["--abort", "--continue", "--quit"]

    /// False only for an action given alone, the one form git accepts it in.
    fileprivate static func startsOperation(_ rest: [String], actions: Set<String>) -> Bool {
        !(rest.count == 1 && actions.contains(rest[0]))
    }

    fileprivate static func beforeDoubleDash(_ rest: [String]) -> [String] {
        guard let index = rest.firstIndex(of: "--") else { return rest }
        return Array(rest[..<index])
    }

    // MARK: The caller's options (h3-sdk-fix-3: the app's review 1 SF1 and MF2)

    /// The work tree, git directory and common directory of a location, and the main work tree above a `.git` common
    /// directory, each lexically and after `realpath`: where an agent of that repository can write (for `isBundleSource`).
    fileprivate static func repositoryRoots(
        _ found: (workTree: String?, gitDirectory: String, commonDirectory: String)
    ) -> [String] {
        var roots = [found.gitDirectory, found.commonDirectory]
        if let workTree = found.workTree { roots.append(workTree) }
        if lastComponent(of: found.commonDirectory) == ".git" { roots.append(parent(of: found.commonDirectory)) }
        var result: [String] = []
        for root in roots {
            for form in [standardized(root)] + (canonicalPath(root).map { [$0] } ?? [])
            where !result.contains(where: { HydrangeaPathBytes.same($0, form) }) {
                result.append(form)
            }
        }
        return result
    }

    /// The keys of a `-c key=value` argv.
    fileprivate static func pinnedPairKeys(_ arguments: [String]) -> [String] {
        stride(from: 0, to: arguments.count - 1, by: 2).compactMap { index in
            guard arguments[index] == "-c" else { return nil }
            let pair = arguments[index + 1]
            return pair.firstIndex(of: "=").map { String(pair[..<$0]) } ?? pair
        }
    }

    /// Section and name lowercased; a subsection is case-sensitive and kept (the app's `normalizedKey`).
    fileprivate static func normalizedKey(_ key: String) -> String {
        guard let first = key.firstIndex(of: "."), let last = key.lastIndex(of: ".") else { return key.lowercased() }
        if first == last { return key.lowercased() }
        return key[..<first].lowercased() + key[first..<key.index(after: last)] + key[key.index(after: last)...].lowercased()
    }

    /// The keys of the caller's `GIT_CONFIG_COUNT` entries (at most 1024, as the app reads them).
    fileprivate static func configCountKeys(_ environment: [String: String]) -> [String] {
        guard let text = environment["GIT_CONFIG_COUNT"], let count = Int(text), count > 0 else { return [] }
        return (0..<min(count, 1024)).compactMap { environment["GIT_CONFIG_KEY_\($0)"] }
    }

    /// The app's `refusedConfigKey`: a fixed key, or one in `alias.*`, `include.*`, `includeIf.*` or `hook.*`.
    fileprivate static func refusedConfigKey(_ key: String, fixedKeys: Set<String>) -> Bool {
        let normalized = normalizedKey(key)
        let section = normalized.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)
        if ["alias", "include", "includeif", "hook"].contains(section ?? "") { return true }
        return fixedKeys.contains(normalized)
    }

    /// The app's `refusedLeadingOption`: only `-c <key>[=<value>]` for a key `refusedConfigKey` allows, `-C <dir>`,
    /// `--git-dir[=]<dir>` and `--work-tree[=]<dir>` pass.
    fileprivate static func refusedLeadingOption(_ leading: [String], fixedKeys: Set<String>) -> Bool {
        var index = 0
        while index < leading.count {
            let argument = leading[index]
            if argument == "-c" {
                guard index + 1 < leading.count else { return true }
                let entry = leading[index + 1]
                let key = entry.firstIndex(of: "=").map { String(entry[..<$0]) } ?? entry
                if refusedConfigKey(key, fixedKeys: fixedKeys) { return true }
                index += 2
            } else if ["-C", "--git-dir", "--work-tree"].contains(argument) {
                guard index + 1 < leading.count else { return true }
                index += 2
            } else if argument.hasPrefix("--git-dir=") || argument.hasPrefix("--work-tree=") {
                index += 1
            } else {
                return true
            }
        }
        return false
    }

    /// The app's `leadingLocationMismatch`: a leading `--git-dir` or `--work-tree` (joined with `cwd` and every `-C`) that
    /// does not name this call's git directory or work tree, after `realpath` where it resolves; with no location, any.
    fileprivate static func leadingLocationMismatch(
        _ leading: [String], cwd: String, gitDirectory: String?, workTree: String?
    ) -> Bool {
        var directory = standardized(absolute(cwd, against: currentDirectory()))
        var givenGitDirectory: String?
        var givenWorkTree: String?
        var index = 0
        while index < leading.count {
            let argument = leading[index]
            let value = index + 1 < leading.count ? leading[index + 1] : nil
            switch argument {
            case "-C":
                if let value, !value.isEmpty { directory = standardized(absolute(value, against: directory)) }
                index += 2
            case "--git-dir":
                givenGitDirectory = value.map { standardized(absolute($0, against: directory)) }
                index += 2
            case "--work-tree":
                givenWorkTree = value.map { standardized(absolute($0, against: directory)) }
                index += 2
            case "-c":
                index += 2
            default:
                if argument.hasPrefix("--git-dir=") {
                    givenGitDirectory = standardized(absolute(String(argument.dropFirst("--git-dir=".count)), against: directory))
                } else if argument.hasPrefix("--work-tree=") {
                    givenWorkTree = standardized(absolute(String(argument.dropFirst("--work-tree=".count)), against: directory))
                }
                index += 1
            }
        }
        func samePlace(_ first: String, _ second: String) -> Bool {
            HydrangeaPathBytes.same(
                canonicalPath(first) ?? standardized(first), canonicalPath(second) ?? standardized(second))
        }
        if let givenGitDirectory {
            guard let gitDirectory, samePlace(givenGitDirectory, gitDirectory) else { return true }
        }
        if let givenWorkTree {
            guard let workTree, samePlace(givenWorkTree, workTree) else { return true }
        }
        return false
    }

    /// What a caller's option does to an inserted flag or a pin (the app's `Undo`).
    fileprivate enum Undo {
        case never
        case always
        case unlessValue(Set<String>, valueless: Bool)
        case onlyValue(Set<String>)
    }

    /// One long option a caller may not use to undo what the rule inserts or pins (the app's `UndoingOption`).
    fileprivate struct UndoingOption {
        let name: String
        let positive: Undo
        let negated: Undo
        let exact: Set<String>

        init(_ name: String, positive: Undo, negated: Undo = .never, exact: Set<String> = []) {
            self.name = name
            self.positive = positive
            self.negated = negated
            self.exact = exact
        }
    }

    fileprivate static let recurseSubmodules = UndoingOption(
        "recurse-submodules", positive: .unlessValue(["no", "false", "off"], valueless: false))
    fileprivate static let diffPrograms: [UndoingOption] = [
        UndoingOption("ext-diff", positive: .always),
        UndoingOption("textconv", positive: .always, exact: ["text"]),
        UndoingOption("submodule", positive: .unlessValue(["short"], valueless: false)),
    ]
    fileprivate static let colours: [UndoingOption] = [
        UndoingOption("color", positive: .unlessValue(["never", "false", "no", "off"], valueless: false)),
        UndoingOption("color-words", positive: .always),
        UndoingOption("word-diff", positive: .onlyValue(["color"])),
    ]
    fileprivate static let ignoreSubmodules = UndoingOption(
        "ignore-submodules", positive: .unlessValue(["dirty", "all"], valueless: true), negated: .always)
    fileprivate static let verifySignatures = UndoingOption("verify-signatures", positive: .always, exact: ["verify"])
    fileprivate static let autostash = UndoingOption("autostash", positive: .always)
    fileprivate static let uploadPack = UndoingOption("upload-pack", positive: .always, negated: .always)
    /// h3-sdk-fix-5-q2 (the app's round 6e, review A2-6, `refFormat`): `prepare` inserts `--ref-format=files` after
    /// `init` and `clone`; a caller's own value other than `files` (also `--ref-format <value>`, the valueless form) and
    /// `--no-ref-format` (git then falls back to `GIT_DEFAULT_REF_FORMAT` and `init.defaultRefFormat`: 2.47.3,
    /// `--ref-format=files --no-ref-format` made a reftable repository) undo it. Refused for every `init` and `clone`.
    fileprivate static let refFormat = UndoingOption(
        "ref-format", positive: .unlessValue(["files"], valueless: false), negated: .always)

    /// The app's `undoingOptions`, entry for entry (round 6a's table; `refFormat` for `init` and `clone` since round 6e).
    fileprivate static let undoingOptions: [String: [UndoingOption]] = [
        "fetch": [
            uploadPack,
            UndoingOption("recurse-submodules-default", positive: .unlessValue(["no", "false", "off"], valueless: false)),
            UndoingOption("write-fetch-head", positive: .always),
            UndoingOption("write-commit-graph", positive: .always),
        ],
        "pull": [uploadPack, autostash, verifySignatures],
        "ls-remote": [uploadPack, UndoingOption("exec", positive: .always, negated: .always)],
        "clone": [
            uploadPack, UndoingOption("recursive", positive: .unlessValue(["no", "false", "off"], valueless: false)),
            refFormat,
        ],
        "init": [refFormat],
        "push": [
            UndoingOption("receive-pack", positive: .always, negated: .always),
            UndoingOption("exec", positive: .always, negated: .always),
        ],
        "diff": diffPrograms + colours + [ignoreSubmodules],
        "log": diffPrograms + colours + [UndoingOption("show-signature", positive: .always)],
        "show": diffPrograms + colours + [UndoingOption("show-signature", positive: .always)],
        "whatchanged": diffPrograms + [UndoingOption("show-signature", positive: .always)],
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
        "update-index": [UndoingOption("split-index", positive: .always)],
    ]

    /// The app's `separateValueShort` and `separateValueLong`: options whose value may be the next argument, so that a
    /// following `--` or `--end-of-options` is that value (over-inclusive on purpose).
    ///
    /// KEEP IN SYNC with the app's two lists, `Sources/NucleicCore/Git/HostGitHardening.swift` lines 978-997 (round 6d
    /// W1 section 7, as of h3-sdk-fix-5-q2). The package cannot import the app, so
    /// `HostGitRunnerRoundFiveTests.valueTakingOptionTablesEqualTheApps` holds a copy of the app's lists and compares
    /// them with these entry for entry (and, when the app's file is next to the package, reads the app's lists from it).
    /// h3-sdk-fix-5-q2 (review sdk-2 P-1): `-l` and the thirteen long options from `initial-branch` to `whitespace`
    /// added; they were missing here since round 6d.
    static let separateValueShort: Set<String> = [
        "-m", "-F", "-C", "-c", "-X", "-s", "-x", "-o", "-b", "-B", "-O", "-S", "-G", "-L", "-j", "-u", "-n", "-e", "-I",
        "-t", "-U", "-l",
    ]
    static let separateValueLong: [String] = [
        "initial-branch", "color-moved-ws", "diff-algorithm", "output-indicator-context", "output-indicator-new",
        "output-indicator-old", "ws-error-highlight", "contents", "ignore-rev", "ignore-revs-file", "create",
        "force-create", "whitespace",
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
        // h3-sdk-fix-4-p2 (review 6 R6-6): `clone --bundle-uri` (2.39+), `clone --revision` (2.49+), and
        // `clone`/`init` `--ref-format`, `--object-format` take the next argument as their value too, so a `--` or
        // `--end-of-options` after them is that value and the scan goes on.
        "bundle-uri", "revision", "ref-format", "object-format",
    ]

    fileprivate static func takesSeparateValue(_ argument: String) -> Bool {
        if separateValueShort.contains(argument) { return true }
        guard argument.hasPrefix("--"), !argument.contains("=") else { return false }
        let name = String(argument.dropFirst(2))
        guard name.count >= 2 else { return false }
        return separateValueLong.contains { $0.hasPrefix(name) }
    }

    /// git's `parse_long_opt` (exact, unique prefix, `--no-<prefix>`, a prefix of `no-`), as the app's `reading`.
    fileprivate static func reading(_ argument: String, as option: UndoingOption) -> (negated: Bool, value: String?)? {
        guard argument.hasPrefix("--"), argument.count > 2 else { return nil }
        let body = argument.dropFirst(2)
        let name = String(body.prefix { $0 != "=" })
        let value: String? = body.contains("=") ? String(body.drop { $0 != "=" }.dropFirst()) : nil
        guard !name.isEmpty, !option.exact.contains(name) else { return nil }
        if option.name.hasPrefix(name) { return (false, value) }
        if name.hasPrefix("no-") {
            let negated = String(name.dropFirst(3))
            if !negated.isEmpty, option.name.hasPrefix(negated) { return (true, value) }
        }
        if "no-".hasPrefix(name) { return (true, value) }
        return nil
    }

    fileprivate static func undoes(_ undo: Undo, value: String?) -> Bool {
        switch undo {
        case .never: return false
        case .always: return true
        case .unlessValue(let safe, let valueless):
            guard let value else { return !valueless }
            return !safe.contains(value.lowercased())
        case .onlyValue(let values):
            guard let value else { return false }
            return values.contains(value.lowercased())
        }
    }

    /// The app's `refusedUndoingOption`: true for the first caller option after the verb (before `--` or
    /// `--end-of-options` that is not an option's value) that undoes an inserted flag or overrides a pin; `clone -u`
    /// (and a short cluster holding `u`) is `--upload-pack`; `merge -m|-F|--message|--file` values are skipped.
    ///
    /// h3-sdk-fix-6-r2 (h3-sdk-linux-1 V1): for a verb that hands what follows the marker to a SECOND git command as its
    /// options (`forwardsPastMarkers`: `pull` and `remote update` and `remote add` to `fetch`), neither `--` nor
    /// `--end-of-options` ends the scan, and `fetch`'s own table applies as well: `pull --end-of-options
    /// --upload-pack=<program> <src> main` was prepared, and plain git ran the program on six versions; `pull --
    /// --upload-pack=<program>` and `remote add -f -- --upload-pack=<program> <url>` ran it too (E, 2.47.3). And a
    /// `worktree add` that names its new branch after the path (`forwardedBranchName`) is refused when that name starts
    /// with `-`: git hands it to a child `git branch` with no `--`.
    fileprivate static func refusedUndoingOption(verb: String, rest: [String]) -> Bool {
        if forwardedBranchName(verb: verb, rest: rest) { return true }
        let forwards = forwardsPastMarkers(verb: verb, rest: rest)
        let options = [recurseSubmodules] + (undoingOptions[verb] ?? []) + (forwards ? undoingOptions["fetch"] ?? [] : [])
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
                if forwards { continue }
                break
            }
            if messageOptions.contains(argument) {
                isValue = true
                continue
            }
            if verb == "clone", argument.hasPrefix("-"), !argument.hasPrefix("--"), argument.count > 1,
                argument.dropFirst().contains("u")
            {
                return true
            }
            let matches = options.compactMap { option in reading(argument, as: option).map { (option: option, read: $0) } }
            let name = String(argument.dropFirst(2).prefix { $0 != "=" })
            let exact = matches.filter { $0.option.name == name || "no-" + $0.option.name == name }
            for match in exact.isEmpty ? matches : exact
            where undoes(match.read.negated ? match.option.negated : match.option.positive, value: match.read.value) {
                return true
            }
        }
        return false
    }

    /// h3-sdk-fix-6-r2 (h3-sdk-linux-1 V1): the forms that hand the arguments after `--` or `--end-of-options` to a
    /// second git command AS OPTIONS, measured with an unknown option after the marker and a marker program as
    /// `--upload-pack` (2.47.3; the Linux pass: 2.39.5, 2.43.7, 2.44.4, 2.45.4, 2.56.1 for `pull`, `remote update`):
    /// - `pull` (to `fetch`): after `--end-of-options` AND after `--` (the program ran both ways);
    /// - `remote update` (to `fetch`): after either marker (ran);
    /// - `remote add` (to `fetch` with `-f`/`--fetch`): the remote's NAME, after either marker, is `fetch`'s first
    ///   argument (`remote add -f -- --upload-pack=<program> <url>` ran it). Every `remote add`, since `-f` has
    ///   abbreviations (`--fe`).
    /// Honoured by every other form tried (the next argument is an operand): `fetch` (also `--multiple`, `--all`),
    /// `merge`, `rebase`, `checkout`, `switch`, `restore`, `stash push`, `commit`, `cherry-pick`, `revert`, `am`, `clone`,
    /// `log`, `diff`, `show`, `push`, `ls-remote`, `archive`, `notes add`, `remote prune`, `remote set-branches`,
    /// `range-diff`, `difftool`, `fsck`; rejected outright: `submodule`, `bisect start`, `gc`, `maintenance run`.
    fileprivate static func forwardsPastMarkers(verb: String, rest: [String]) -> Bool {
        switch verb {
        case "pull":
            return true
        case "remote":
            let subcommand = rest.first { !$0.hasPrefix("-") }
            return subcommand == "update" || subcommand == "add"
        default:
            return false
        }
    }

    /// h3-sdk-fix-6-r2 (h3-sdk-linux-1 V1): `worktree add <path>` with no `-b`, `-B`, `--detach`/`-d` or `--orphan`
    /// names its new branch after the path's last component and creates it with a child `git branch <name> <commit>`,
    /// no `--` before the name (E: `worktree add <dir>/--zz-unknown`, with or without `--end-of-options`, failed in `git
    /// branch`'s option parser). True when that name would start with `-` (cut at the `/` byte). The package's only
    /// form, `worktree add --no-checkout --detach <path> <base>`, makes no branch.
    ///
    /// h3-sdk-fix-8 (S7-5; the app's Y6g-4): `--reason` is recognised as git reads it, abbreviations included
    /// (`--r`, `--re`, … `--reaso`: `spellsLongOption`), so its value is never taken for the path (`worktree add --lock
    /// --re r <dir>/-x` passed before). And a branch named explicitly (`-b`/`-B`: the next argument, or the rest of the
    /// cluster, `-bname`, `-fb name`) whose name starts with `-` is refused too: git hands that name to the same child
    /// `git branch` with no `--`.
    ///
    /// h3-sdk-fix-10 (P10-1, TW-Y6i-4; the app's H3-D192, rounds 6h to 6j): git parses options after operands too
    /// (`worktree add <dir> -b <name>`), so EVERY argument is read before the decision. (1) An explicit `-b`/`-B` name
    /// starting with `-` anywhere refuses (it no longer ends the scan at the first explicit name, so `-b ok <dir> -B -x`
    /// refuses). (2) `--detach`/`-d`/`--orphan[=]` exempt only the DERIVED name (the first operand's last component);
    /// `--no-detach` and `--no-orphan`, exact or abbreviated to at least three bytes (`spellsLongOption`), clear that
    /// exemption (git's booleans: the last one wins, and the branch name is derived again). (3) With two operands or more
    /// a second operand (the commit-ish) whose first byte is `-` is refused whatever the options say: git's guess of a
    /// remote branch then runs a child `git branch` with that word as an option (measured on Apple git 2.54: `-b nb`,
    /// `--detach --no-detach` and `--orphan --no-orphan` let git rename the current branch). No ref name starts with `-`,
    /// so an honest call loses nothing. Options not known here (a cluster, an abbreviation) only make the check run where
    /// it might not be needed. The package's only form (`--no-checkout --detach <path> <base>`) is unchanged.
    fileprivate static func forwardedBranchName(verb: String, rest: [String]) -> Bool {
        guard verb == "worktree", rest.first == "add" else { return false }
        var index = 1
        var optionsEnded = false
        var namesNoDerivedBranch = false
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
                    if named.name.first == UInt8(ascii: "-") { return true }
                    if named.tookNext { index += 1 }
                    namesNoDerivedBranch = true
                    continue
                }
                if argument == "--no-detach" || argument == "--no-orphan"
                    || spellsLongOption(argument, "--no-detach") || spellsLongOption(argument, "--no-orphan")
                {
                    namesNoDerivedBranch = false
                    continue
                }
                if ["--detach", "-d", "--orphan"].contains(argument) || argument.hasPrefix("--orphan=") {
                    namesNoDerivedBranch = true
                    continue
                }
                if spellsLongOption(argument, "--reason") {
                    index += 1
                    continue
                }
                if argument.hasPrefix("-"), argument != "-" { continue }
            }
            operands.append(argument)
        }
        if operands.count >= 2, operands[1].utf8.first == 0x2D { return true }
        guard !namesNoDerivedBranch, let path = operands.first else { return false }
        // The last component as git takes it (trailing `/` bytes dropped), by bytes. Any option not known here (a
        // cluster such as `-fb x`, an abbreviation) only makes the check run where it might not be needed.
        var bytes = Array(path.utf8)[...]
        while bytes.last == HydrangeaPathBytes.slash { bytes = bytes.dropLast() }
        let name = bytes.lastIndex(of: HydrangeaPathBytes.slash).map { bytes[($0 + 1)...] } ?? bytes
        return name.first == UInt8(ascii: "-")
    }

    /// h3-sdk-fix-8 (S7-5): the branch a `worktree add` option names explicitly, as git's parser reads a short cluster
    /// holding `b` or `B` (`-b`, `-B`, `-fb`, `-bname`): the bytes after that letter, else `next` (empty when there is
    /// none). Nil for every other argument (a long option, an operand, a cluster without `b`/`B`).
    ///
    /// h3-sdk-fix-10 (P10-1): also says whether the name was the NEXT argument (`tookNext`: `next` was given, so the
    /// caller skips it), so the scan can go on past an explicit name.
    fileprivate static func explicitBranchName(_ argument: String, next: String?) -> (name: [UInt8], tookNext: Bool)? {
        let bytes = Array(argument.utf8)
        guard bytes.count >= 2, bytes[0] == UInt8(ascii: "-"), bytes[1] != UInt8(ascii: "-"),
            let at = bytes.firstIndex(where: { $0 == UInt8(ascii: "b") || $0 == UInt8(ascii: "B") })
        else { return nil }
        let attached = bytes[(at + 1)...]
        if !attached.isEmpty { return (Array(attached), false) }
        return (Array((next ?? "").utf8), next != nil)
    }

    /// h3-d-fix-3 item 1 in the package's form (the package has no agent-writable roots, so the rule applies to every
    /// `init` it runs): the directory `init` makes its repository in (its operand, else the start directory after `-C`)
    /// must not already hold one: no `.git` entry of any kind (a real directory with a `commondir`, a link, a file: git
    /// follows them and rewrites what they name), and for `--bare` no `HEAD`, `config` or `commondir` in it. A named
    /// separate git directory or template directory is refused (no package caller passes one). Nil when it may run.
    fileprivate static func initRefusal(args: [String], cwd: String) -> HostGitSDKRefusal? {
        guard let parsed = parsedInit(args) else { return nil }
        if parsed.refused { return .verbRefusedInProfile }
        let target = initTargetPath(args: args, cwd: cwd, operand: parsed.operand)
        let names = parsed.bare ? ["HEAD", "config", "commondir"] : [".git"]
        for name in names where entryKind(joined(target, name), followingLinks: false) != .missing {
            return .pointerMismatch
        }
        return nil
    }

    /// `init`'s arguments after the verb, as `initRefusal` reads them: `--bare`, the first operand, and whether a
    /// separate git directory or a template directory is named (refused). Nil when there is no verb.
    fileprivate static func parsedInit(_ args: [String]) -> (bare: Bool, operand: String?, refused: Bool)? {
        guard let index = verbIndex(of: args) else { return nil }
        let rest = Array(args[(index + 1)...])
        var bare = false
        var operand: String?
        var position = 0
        var optionsEnded = false
        while position < rest.count {
            let argument = rest[position]
            position += 1
            if !optionsEnded, argument == "--" {
                optionsEnded = true
                continue
            }
            if !optionsEnded, argument.hasPrefix("--") {
                let name = String(argument.prefix { $0 != "=" })
                if name.count >= 4, "--separate-git-dir".hasPrefix(name) { return (bare, operand, true) }
                if name.count >= 3, "--template".hasPrefix(name) { return (bare, operand, true) }
                // h3-sdk-fix-8 (S7-5): options as git reads them. `--ba` is `--bare` and `--no-bare` (`--no-b`) undoes
                // it, the last one winning: which names the target is checked for follows. `--initial`, `--obj`, `--ref`
                // take the next argument as their value as the full names do, so it is never taken for the target.
                if name == "--bare" || spellsLongOption(argument, "--bare") {
                    bare = true
                } else if spellsNegatedLongOption(argument, "bare") {
                    bare = false
                }
                if ["--initial-branch", "--object-format", "--ref-format"].contains(where: {
                    spellsLongOption(argument, $0)
                }) {
                    position += 1
                }
                continue
            }
            if !optionsEnded, argument.hasPrefix("-"), argument.count > 1 {
                // `-b <name>`, also as the last letter of a cluster (`-qb <name>`); `-bname` holds its value.
                let letters = Array(argument.utf8.dropFirst())
                if let at = letters.firstIndex(of: UInt8(ascii: "b")), at == letters.count - 1 { position += 1 }
                continue
            }
            if operand == nil { operand = argument }
        }
        return (bare, operand, false)
    }

    /// The directory `init` makes its repository in: its operand, else the start directory after `-C`.
    fileprivate static func initTargetPath(args: [String], cwd: String, operand: String?) -> String {
        let start = startDirectory(cwd: cwd, args: args)
        return operand.map { standardized(absolute($0, against: start)) } ?? start
    }

    /// The calls the autostash gate refuses while an autostash exists: the app's `HostGitArgs.isAutostashGated`
    /// (`Sources/NucleicCore/Git/GitRunner.swift`, round 6e, review A1 S2-1), rule for rule (h3-sdk-fix-5-q2).
    /// - REFUSED: every form of `merge`, `rebase`, `cherry-pick`, `revert` and `am` EXCEPT the lone exact `<verb>
    ///   --quit` (one argument after the verb, `--quit` by bytes); every `pull`; every `commit`.
    ///   Applied by git (the app's evidence, `h3-6d-w1.md` section 1, `h3-6d-review-a1.md` section (A)): `merge`
    ///   (`finish`, the abort branch, a failed fast-forward), `pull`, every `commit`, the end of a rebase (`--continue`,
    ///   `--skip`, `--abort`), and the STARTING forms that run a child `git commit` (`cherry-pick -e`, `revert -e`,
    ///   `rebase -r` with a merge in range: 2.47.3 "Applied autostash."). Every form of these verbs is refused rather
    ///   than each option that starts one being chased.
    /// - PASS (they only store an autostash in the stash list, never apply it): the lone `--quit` of those five verbs
    ///   (`merge --quit`: `remove_merge_branch_state`; `rebase --quit`: `save_autostash`; `cherry-pick`, `revert`,
    ///   `am --quit`: `remove_branch_state`), `checkout`, `reset` in every form, `stash` in every form, and every other
    ///   verb. An abbreviated `--qui`, or `--quit` beside any other argument, is gated.
    /// Before this round the package refused every `rebase` form, but `cherry-pick`/`revert`/`am` only with an action
    /// option (a starting `cherry-pick -e` passed) and also refused the lone `--quit` forms.
    static func appliesAutostash(verb: String, rest: [String]) -> Bool {
        switch verb {
        case "pull", "commit":
            return true
        case "merge", "rebase", "cherry-pick", "revert", "am":
            return !(rest.count == 1 && HydrangeaPathBytes.same(rest[0], "--quit"))
        default:
            return false
        }
    }

    /// The autostash files git applies, relative to the call's git directory (h3-sdk-fix-4-p2): `MERGE_AUTOSTASH`, and
    /// `autostash` inside `rebase-merge` and `rebase-apply`; and since h3-sdk-fix-5-q2 a line `<id> MERGE_AUTOSTASH` in
    /// the common directory's `packed-refs` (`autostashFinding`).
    static let autostashFiles = ["MERGE_AUTOSTASH", "rebase-merge/autostash", "rebase-apply/autostash"]

    /// `packed-refs` is searched up to this size; a larger one refuses (the app's `HostGitAutostash.packedRefsLimit`).
    static let packedRefsLimit = 1 << 30
    /// The bytes read from `packed-refs` at a time (the app's `chunkSize`).
    static let packedRefsChunkSize = 64 * 1024

    /// Whether git could find an autostash for a call located at `gitDirectory` (G) and `commonDirectory` (C), the
    /// location's REAL directories (never the profile's `S`). nil: nothing there.
    /// - G is read through `WrittenNames.listing` (opened without following a link, entries by folded name: on a volume
    ///   that ignores letter case git opens `merge_autostash` as `MERGE_AUTOSTASH`). Any entry at `MERGE_AUTOSTASH` is
    ///   `.autostash("merge")`; `autostash` inside a real `rebase-merge`/`rebase-apply` is `.autostash(<state>)`.
    /// - h3-sdk-fix-5-q2 (review sdk-2 A-1, confirmed on 2.47.3 in a main and a linked worktree): git also applies a
    ///   `MERGE_AUTOSTASH` named ONLY by a line `<id> MERGE_AUTOSTASH` in `packed-refs`, with no loose file. git reads
    ///   `packed-refs` from the common directory: for a main checkout C is G (`<work tree>/.git`); for a linked worktree
    ///   C is the main `.git` that `<G>/commondir` names (the worktree's ref store falls back to the common packed
    ///   store); under the package's profile `GIT_COMMON_DIR` is `S`, whose `packed-refs` is a link to `<C>/packed-refs`
    ///   (`HostGitSDKProfile.linkedChildren`), so the file read here is the one git reads either way. Searched by
    ///   `packedRefsHoldAutostash`: `.autostash("packed-refs")`.
    /// - What the look cannot read is a refusal of the LOCATION, as the app maps it (round 6e, `Finding.location`), not
    ///   the autostash refusal: G or C not a real directory, `.pointerMismatch`; G that cannot be listed (step 5b's
    ///   reasons: non-ASCII names, two names that fold alike, too many entries), a `rebase-merge`/`rebase-apply` that is
    ///   not a real directory (git follows a link there) or cannot be listed, a `packed-refs` that is a link, not a
    ///   regular file, over `packedRefsLimit` or unreadable: `.linkBelowRoot`. Never assumed absent.
    static func autostashFinding(gitDirectory: String, commonDirectory: String) -> HostGitSDKAutostashFinding? {
        guard WrittenNames.kind(at: gitDirectory) == .directory else {
            return .location(.pointerMismatch, "git-directory")
        }
        guard let entries = WrittenNames.listing(gitDirectory, allowingLinks: WrittenNames.linkAllowed) else {
            return .location(.linkBelowRoot, "git-directory")
        }
        if entries.kind("MERGE_AUTOSTASH") != nil { return .autostash("merge") }
        for state in ["rebase-merge", "rebase-apply"] {
            guard let kind = entries.kind(state) else { continue }
            guard kind == .directory, let inside = WrittenNames.listing(WrittenNames.join(gitDirectory, state)) else {
                return .location(.linkBelowRoot, state)
            }
            if inside.kind("autostash") != nil { return .autostash(state) }
        }
        switch packedRefsHoldAutostash(commonDirectory: commonDirectory) {
        case .absent: return nil
        case .present: return .autostash("packed-refs")
        case .commonUnopenable: return .location(.pointerMismatch, "common-directory")
        case .unknown: return .location(.linkBelowRoot, "packed-refs")
        }
    }

    /// What `packedRefsHoldAutostash` found.
    enum PackedRefsAutostash: Equatable { case absent, present, commonUnopenable, unknown }

    /// A line `<anything without a space> MERGE_AUTOSTASH` in `<commonDirectory>/packed-refs` (the refname compared byte
    /// for byte, the line's boundaries checked: `refs/heads/xMERGE_AUTOSTASH` is no match), the app's
    /// `packedRefsHoldAutostash` (round 6e): C opened as a directory without following a link, `packed-refs` opened
    /// relative to that descriptor without following a link and without blocking, a regular file of at most
    /// `packedRefsLimit` bytes, read in `packedRefsChunkSize` chunks through `PackedRefsScan` (only the open line's state
    /// is carried, so a name, a space or a newline cut by a chunk boundary is still read as one line). No file: absent.
    static func packedRefsHoldAutostash(commonDirectory: String) -> PackedRefsAutostash {
        #if os(Windows)
        let path = WrittenNames.join(commonDirectory, "packed-refs")
        switch WrittenNames.kind(at: path) {
        case .missing: return .absent
        case .regular: break
        default: return .unknown
        }
        guard let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber,
            size.intValue <= packedRefsLimit, let data = FileManager.default.contents(atPath: path),
            data.count <= packedRefsLimit
        else { return .unknown }
        var scan = PackedRefsScan()
        data.withUnsafeBytes { scan.feed($0) }
        return scan.finish() ? .present : .absent
        #else
        var common: Int32
        repeat {
            common = open(commonDirectory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        } while common < 0 && errno == EINTR
        guard common >= 0 else { return .commonUnopenable }
        defer { _ = close(common) }
        var descriptor: Int32
        repeat {
            descriptor = openat(common, "packed-refs", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_NOCTTY)
        } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else { return errno == ENOENT ? .absent : .unknown }
        defer { _ = close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, UInt32(info.st_mode) & UInt32(S_IFMT) == UInt32(S_IFREG),
            info.st_size >= 0, UInt64(info.st_size) <= UInt64(packedRefsLimit)
        else { return .unknown }
        let flags = fcntl(descriptor, F_GETFL)
        if flags >= 0 { _ = fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) }
        var scan = PackedRefsScan()
        var total = 0
        var chunk = [UInt8](repeating: 0, count: packedRefsChunkSize)
        while true {
            let count = chunk.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                return .unknown
            }
            if count == 0 { break }
            total += count
            guard total <= packedRefsLimit else { return .unknown }
            chunk.withUnsafeBytes { scan.feed(UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
            if scan.found { return .present }
        }
        return scan.finish() ? .present : .absent
        #endif
    }

    /// The app's `HostGitAutostash.PackedRefsScan` (round 6e), ported: the search for a line `<anything without a
    /// space> MERGE_AUTOSTASH` across chunks. Each chunk is cut into line pieces at the byte `\n`; within a line the
    /// first space is found, and the bytes after it are compared with the name piece by piece. Only the state of the
    /// open line is carried to the next chunk (before its first space; how many bytes of the name matched after it; or
    /// no longer a match). Present exactly when some line, the last one without a newline included, holds after its
    /// first space exactly the bytes `MERGE_AUTOSTASH`.
    struct PackedRefsScan {
        private static let wanted = Array("MERGE_AUTOSTASH".utf8)
        private enum State: Equatable {
            case beforeSpace
            case matched(Int)
            case mismatch
        }
        private var state = State.beforeSpace
        /// A line that ended (a newline seen) held the name.
        private(set) var found = false

        init() {}

        mutating func feed(_ chunk: UnsafeRawBufferPointer) {
            guard !found else { return }
            let count = chunk.count
            var offset = 0
            while offset < count && !found {
                var lineEnd = offset
                while lineEnd < count && chunk[lineEnd] != 0x0A { lineEnd += 1 }
                consume(chunk, from: offset, to: lineEnd)
                if lineEnd < count {
                    endLine()
                    offset = lineEnd + 1
                } else {
                    offset = count
                }
            }
        }

        /// The end of the file: the last line, when it has no newline, ends here.
        mutating func finish() -> Bool {
            endLine()
            return found
        }

        /// The bytes `start..<end` of one line (no newline among them).
        private mutating func consume(_ chunk: UnsafeRawBufferPointer, from start: Int, to end: Int) {
            var position = start
            while position < end {
                switch state {
                case .mismatch:
                    return
                case .beforeSpace:
                    while position < end && chunk[position] != 0x20 { position += 1 }
                    guard position < end else { return }
                    position += 1
                    state = .matched(0)
                case .matched(let matched):
                    let length = end - position
                    guard matched + length <= Self.wanted.count else {
                        state = .mismatch
                        return
                    }
                    var equal = true
                    for index in 0..<length where chunk[position + index] != Self.wanted[matched + index] {
                        equal = false
                        break
                    }
                    state = equal ? .matched(matched + length) : .mismatch
                    return
                }
            }
        }

        private mutating func endLine() {
            if state == .matched(Self.wanted.count) { found = true }
            state = .beforeSpace
        }
    }

    /// Byte containment (review 10): `String.contains` searches by `Character`.
    fileprivate static func containsBytes(_ text: String, _ needle: String) -> Bool {
        let haystack = Array(text.utf8)
        let pattern = Array(needle.utf8)
        guard !pattern.isEmpty, haystack.count >= pattern.count else { return pattern.isEmpty }
        for start in 0...(haystack.count - pattern.count) where haystack[start..<(start + pattern.count)].elementsEqual(pattern) {
            return true
        }
        return false
    }

    /// The app's `ResolverCall.updatesOtherRefs` (b-fix-4 D5, round 5b): the verbs that write refs or reflogs other
    /// than the current branch's and the stash's, for which step 5b walks every ref and reflog.
    ///
    /// h3-sdk-fix-6-r2 (review sdk-3 F-5, the app's RB-13): `symbolic-ref` only in a form that writes
    /// (`symbolicRefWrites`). `symbolic-ref -q HEAD` (the follower's `replayRoot`, the lanes, the service, the
    /// snapshotter) reads: it walked up to 50,000 entries below `refs` and `logs/refs` on every call, and a repository
    /// past that bound was refused `.linkBelowRoot`, which `replayRoot` then reported as "the root checkout is not on
    /// <branch>".
    fileprivate static func updatesOtherRefs(_ args: [String]) -> Bool {
        guard let index = verbIndex(of: args) else { return false }
        let verb = args[index]
        let operands = Array(args[(index + 1)...])
        let always: Set<String> = [
            "push", "fetch", "pull", "branch", "tag", "update-ref", "stash", "notes", "replace", "checkout",
            "switch", "rebase", "bisect", "pack-refs", "gc", "reflog", "maintenance",
        ]
        if always.contains(verb) { return true }
        let sub = operands.first { !$0.hasPrefix("-") }
        switch verb {
        case "symbolic-ref":
            return symbolicRefWrites(operands)
        case "worktree":
            return sub == "add"
        case "remote":
            guard let sub else { return false }
            switch sub {
            case "show", "get-url", "set-url", "set-branches": return false
            // h3-sdk-fix-8 (S7-5): `--fetch` as git reads it (`--f`, `--fe`, …), and `-f` inside a cluster (`-ft x`).
            case "add":
                return operands.contains { spellsLongOption($0, "--fetch") || shortClusterHolds($0, "f") }
            default: return true
            }
        default:
            return false
        }
    }

    /// h3-sdk-fix-6-r2 (review sdk-3 F-5): whether `symbolic-ref <rest>` writes. It reads exactly when it names one ref
    /// (one operand) and every option is one of the reading ones: `-q`/`--quiet`, `--short`/`--no-short`,
    /// `--recurse`/`--no-recurse`. Anything else (a second operand, the new target; `-d`/`--delete`; `-m <reason>`; an
    /// option not listed, an abbreviation included) is treated as a write, as before.
    static func symbolicRefWrites(_ rest: [String]) -> Bool {
        let reading: Set<String> = ["-q", "--quiet", "--short", "--no-short", "--recurse", "--no-recurse"]
        var operands = 0
        var optionsEnded = false
        for argument in rest {
            if !optionsEnded, argument == "--" || argument == "--end-of-options" {
                optionsEnded = true
                continue
            }
            if !optionsEnded, argument.hasPrefix("-"), argument != "-" {
                guard reading.contains(argument) else { return true }
                continue
            }
            operands += 1
        }
        return operands != 1
    }

    /// Row b (3.4, H3-D54): emitted for git 2.55 and later and for an unknown version; nothing is refused by version.
    fileprivate static func hookSwitchesPinned(gitVersion: String?) -> Bool {
        guard let version = parsedVersion(gitVersion) else { return true }
        return version.major > 2 || (version.major == 2 && version.minor >= 55)
    }

    /// Single quotes for a POSIX shell, as git reads `GIT_SSH_COMMAND`.
    fileprivate static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The first executable regular file named `name` in `searchPath`; nil when none.
    fileprivate static func locate(_ name: String, in searchPath: [String]) -> String? {
        #if os(Windows)
        let names = [name + ".exe", name]
        #else
        let names = [name]
        #endif
        for directory in searchPath {
            for candidate in names {
                let path = directory + "/" + candidate
                if FileManager.default.isExecutableFile(atPath: path),
                    entryKind(path, followingLinks: true) == .regular
                {
                    return path
                }
            }
        }
        return nil
    }

    /// Absent from every call, inherited or the caller's (3.6.4; the app's `absentKeys`, h3-c-fix-2 item 3).
    fileprivate static let absentKeys: [String] = [
        "GIT_EXTERNAL_DIFF", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG", "GIT_PROXY_COMMAND", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_EXEC_PATH", "GIT_TEMPLATE_DIR", "GIT_CEILING_DIRECTORIES", "GIT_NAMESPACE", "GIT_REPLACE_REF_BASE",
        "GIT_SHALLOW_FILE", "GIT_GRAFT_FILE", "GIT_QUARANTINE_PATH", "GIT_ATTR_SOURCE", "GIT_INDEX_VERSION",
        "GIT_REDIRECT_STDIN", "GIT_REDIRECT_STDOUT", "GIT_REDIRECT_STDERR",
        // Round 4b (git 2.56, `setup.c`): overrides the repository's `extensions.refStorage`, payload (a location) included.
        "GIT_REFERENCE_BACKEND",
        // h3-sdk-fix-5-q2 (the app's round 6e, A2-6): the default format of a new repository (2.44+); `reftable` there
        // made `init` create a repository the package then refuses. `--ref-format=files` is inserted as well.
        "GIT_DEFAULT_REF_FORMAT",
    ]

    /// Which inherited keys never reach git (3.6.4); the caller's own values are merged afterwards.
    fileprivate static func removedFromInherited(_ key: String) -> Bool {
        let removed: Set<String> = [
            "GIT_CONFIG_COUNT", "GIT_SSH", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_DIR", "GIT_COMMON_DIR",
            "GIT_WORK_TREE", "GIT_NO_LAZY_FETCH", "GIT_LITERAL_PATHSPECS", "GIT_GLOB_PATHSPECS", "GIT_NOGLOB_PATHSPECS",
            "GIT_ICASE_PATHSPECS",
        ]
        return removed.contains(key) || absentKeys.contains(key) || key.hasPrefix("GIT_CONFIG_KEY_")
            || key.hasPrefix("GIT_CONFIG_VALUE_") || key.hasPrefix("GIT_TEST_")
    }

    // MARK: Paths

    fileprivate static func currentDirectory() -> String { FileManager.default.currentDirectoryPath }

    // h3-sdk-fix-4-p2 (review 10): every helper below works on BYTES. A `/` merges into one grapheme cluster with a
    // combining mark after it or a Prepend code point before it, so `Character`-level `lastIndex(of: "/")` and
    // `hasPrefix(root + "/")` miss slashes the kernel walks through, and `==` takes two normal forms as one name.

    #if os(Windows)
    fileprivate static func isAbsolutePath(_ path: String) -> Bool { (path as NSString).isAbsolutePath }
    #else
    /// A leading `/` byte (`NSString.isAbsolutePath` also takes `~…`, which nothing here expands).
    fileprivate static func isAbsolutePath(_ path: String) -> Bool { path.utf8.first == HydrangeaPathBytes.slash }
    #endif

    fileprivate static func absolute(_ path: String, against base: String) -> String {
        isAbsolutePath(path) ? path : joined(base, path)
    }

    /// Everything before the last `/` byte; `/` for a path with none or one at the start only.
    fileprivate static func parent(of path: String) -> String {
        guard path != "/" else { return "/" }
        return HydrangeaPathBytes.parent(path) ?? "/"
    }

    /// After the last `/` byte (or `\`, for `git.exe`), the whole path when there is none.
    fileprivate static func lastComponent(of path: String) -> String {
        let bytes = Array(path.utf8)
        guard let cut = bytes.lastIndex(where: { $0 == HydrangeaPathBytes.slash || $0 == 0x5C }) else { return path }
        return String(decoding: bytes[(cut + 1)...], as: UTF8.self)
    }

    fileprivate static func joined(_ directory: String, _ name: String) -> String {
        directory == "/" ? "/" + name : directory + "/" + name
    }

    /// "Inside" compares whole components, as bytes; a path is inside itself and everything is inside `/`.
    fileprivate static func isInside(_ path: String, _ root: String) -> Bool {
        HydrangeaPathBytes.isInside(path, root)
    }

    /// The starting directory after the caller's `-C` options (applied in order, each relative to the last).
    fileprivate static func startDirectory(cwd: String, args: [String]) -> String {
        var start = standardized(absolute(cwd, against: currentDirectory()))
        let end = verbIndex(of: args) ?? args.count
        var index = 0
        while index < end {
            if args[index] == "-C", index + 1 < args.count {
                start = standardized(absolute(args[index + 1], against: start))
                index += 2
            } else if globalOptionsWithValue.contains(args[index]) {
                index += 2
            } else {
                index += 1
            }
        }
        return start
    }

    fileprivate static func givenGitDirectoryOptions(_ args: [String], start: String)
        -> (gitDirectory: String?, workTree: String?)
    {
        var gitDirectory: String?
        var workTree: String?
        let end = verbIndex(of: args) ?? args.count
        var index = 0
        while index < end {
            let argument = args[index]
            if argument == "--git-dir" || argument == "--work-tree", index + 1 < args.count {
                let value = standardized(absolute(args[index + 1], against: start))
                if argument == "--git-dir" { gitDirectory = value } else { workTree = value }
                index += 2
                continue
            }
            if argument.hasPrefix("--git-dir=") {
                gitDirectory = standardized(absolute(String(argument.dropFirst("--git-dir=".count)), against: start))
            } else if argument.hasPrefix("--work-tree=") {
                workTree = standardized(absolute(String(argument.dropFirst("--work-tree=".count)), against: start))
            }
            index += globalOptionsWithValue.contains(argument) ? 2 : 1
        }
        return (gitDirectory, workTree)
    }

    /// The nearest directory at or above `path` (lexically) with an entry named `.git`.
    fileprivate static func enclosingWorkTree(of path: String) -> String? {
        var directory = path
        while true {
            if entryKind(joined(directory, ".git"), followingLinks: false) != .missing { return directory }
            if directory == "/" { return nil }
            directory = parent(of: directory)
        }
    }

    // MARK: The walk (3.5.1 steps 3 to 7, in the SDK's form of 3.5.3)

    fileprivate static func walk(from start: String)
        -> Result<(workTree: String?, gitDirectory: String, commonDirectory: String)?, HostGitSDKRefusal>
    {
        var directory = start
        while true {
            let dotGit = joined(directory, ".git")
            if entryKind(dotGit, followingLinks: false) != .missing {
                return locate(workTree: directory, below: start)
            }
            // git's own order: the starting directory is itself a bare repository (3.5.1 step 7).
            if directory == start, isBareRepository(directory) {
                guard let common = canonicalPath(directory) else { return .failure(.pointerMismatch) }
                guard entryKind(joined(common, "commondir"), followingLinks: false) == .missing else {
                    return .failure(.pointerMismatch)
                }
                if let refusal = checkCommonDirectoryChildren(common) { return .failure(refusal) }
                return .success((nil, common, common))
            }
            if directory == "/" { return .success(nil) }
            directory = parent(of: directory)
        }
    }

    /// `W` was found lexically; `W` itself and every component between `W` and `start` must be real directories, and
    /// only `W`'s parent is resolved with `realpath` (3.5.3, H3-D33).
    fileprivate static func locate(workTree lexical: String, below start: String)
        -> Result<(workTree: String?, gitDirectory: String, commonDirectory: String)?, HostGitSDKRefusal>
    {
        var path = start
        while true {
            guard entryKind(path, followingLinks: false) == .directory else { return .failure(.pointerMismatch) }
            if path == lexical { break }
            path = parent(of: path)
        }
        let workTree: String
        if lexical == "/" {
            workTree = "/"
        } else {
            guard let parentPath = canonicalPath(parent(of: lexical)) else { return .failure(.pointerMismatch) }
            workTree = joined(parentPath, lastComponent(of: lexical))
        }
        guard entryKind(workTree, followingLinks: false) == .directory else { return .failure(.pointerMismatch) }
        let dotGit = joined(workTree, ".git")
        switch entryKind(dotGit, followingLinks: false) {
        case .regular:
            return linkedWorktree(workTree: workTree, lexicalWorkTree: lexical)
        case .directory:
            guard canonicalPath(dotGit) == dotGit,
                entryKind(joined(dotGit, "commondir"), followingLinks: false) == .missing
            else { return .failure(.pointerMismatch) }
            if let refusal = checkCommonDirectoryChildren(dotGit) { return .failure(refusal) }
            return .success((workTree, dotGit, dotGit))
        case .missing:
            return .failure(.pointerMismatch)
        case .link, .other:
            return .failure(.gitEntryNotRegular)
        }
    }

    /// Step 4 in its structural form (3.5.3, H3-D13).
    fileprivate static func linkedWorktree(workTree: String, lexicalWorkTree: String)
        -> Result<(workTree: String?, gitDirectory: String, commonDirectory: String)?, HostGitSDKRefusal>
    {
        guard let pointer = readSmallRegularFile(joined(workTree, ".git")),
            let target = pointerTarget(pointer, relativeTo: workTree)
        else { return .failure(.pointerMismatch) }
        let name = lastComponent(of: target)
        let worktrees = parent(of: target)
        guard HydrangeaPathBytes.isComponent(name), HydrangeaPathBytes.same(lastComponent(of: worktrees), "worktrees")
        else {
            return .failure(.pointerMismatch)
        }
        let common = parent(of: worktrees)
        guard let resolvedCommon = canonicalPath(common), HydrangeaPathBytes.same(resolvedCommon, common),
            let resolvedTarget = canonicalPath(target), HydrangeaPathBytes.same(resolvedTarget, target),
            entryKind(common, followingLinks: false) == .directory,
            entryKind(target, followingLinks: false) == .directory,
            entryKind(joined(common, "commondir"), followingLinks: false) == .missing
        else { return .failure(.pointerMismatch) }
        guard let commondirBytes = readSmallRegularFile(joined(target, "commondir")) else {
            return .failure(.pointerMismatch)
        }
        // Every comparison below is by bytes (review 10): on ext4 and for git, `caf\u{E9}` and `cafe\u{301}` name two
        // directories, which Swift's `==` takes as one.
        guard let commondir = trimmedLine(commondirBytes), !commondir.isEmpty,
            HydrangeaPathBytes.same(standardized(absolute(commondir, against: target)), common)
        else {
            return .failure(.pointerMismatch)
        }
        guard let backBytes = readSmallRegularFile(joined(target, "gitdir")) else { return .failure(.pointerMismatch) }
        guard let back = trimmedLine(backBytes), !back.isEmpty, isAbsolutePath(back) else {
            return .failure(.pointerMismatch)
        }
        let backLink = standardized(back)
        let expected = joined(workTree, ".git")
        // The back-link names this worktree's `.git` in either spelling of the same directory: the canonical one, the
        // lexical one, or one whose parent resolves to the work tree (lanes write `/var/…` on macOS).
        let backParent = canonicalPath(parent(of: backLink)).map { joined($0, lastComponent(of: backLink)) }
        guard HydrangeaPathBytes.same(backLink, expected) || HydrangeaPathBytes.same(backLink, joined(lexicalWorkTree, ".git"))
            || backParent.map({ HydrangeaPathBytes.same($0, expected) }) == true
        else {
            return .failure(.pointerMismatch)
        }
        if let refusal = checkCommonDirectoryChildren(common, ownAdmin: target) { return .failure(refusal) }
        return .success((workTree, target, common))
    }

    /// `gitdir: <path>`, relative to the work tree when not absolute, standardised lexically. By bytes: the prefix, then
    /// spaces and tabs; nil for a file that is not UTF-8.
    fileprivate static func pointerTarget(_ bytes: [UInt8], relativeTo workTree: String) -> String? {
        guard let line = trimmedLine(bytes) else { return nil }
        let prefix = Array("gitdir:".utf8)
        guard line.utf8.starts(with: prefix) else { return nil }
        let rest = Array(line.utf8.dropFirst(prefix.count).drop { $0 == 0x20 || $0 == 0x09 })
        guard !rest.isEmpty, let path = HydrangeaPathBytes.string(rest) else { return nil }
        return standardized(absolute(path, against: workTree))
    }

    /// The first line, without its line end, spaces and tabs trimmed; cut and trimmed as bytes (a `\r\n` is one
    /// `Character`, and a name may start with a combining mark). Nil when the line is not UTF-8 (a name read from
    /// disk on Linux may not be), so it never becomes another name through U+FFFD.
    fileprivate static func trimmedLine(_ bytes: [UInt8]) -> String? {
        var line = Array(bytes.prefix { $0 != 0x0A })
        while let last = line.last, last == 0x0D || last == 0x20 || last == 0x09 { line.removeLast() }
        let start = line.firstIndex { $0 != 0x20 && $0 != 0x09 } ?? line.count
        return HydrangeaPathBytes.string(Array(line[start...]))
    }

    /// `HEAD` a regular file, `objects` and `refs` directories.
    fileprivate static func isBareRepository(_ directory: String) -> Bool {
        entryKind(joined(directory, "HEAD"), followingLinks: false) == .regular
            && entryKind(joined(directory, "objects"), followingLinks: false) == .directory
            && entryKind(joined(directory, "refs"), followingLinks: false) == .directory
    }

    /// Step 5a: the common directory's children, each absent or of its kind; `HEAD` must exist. h3-sdk-fix-9 (S8-2):
    /// then the files git reads whole are size-checked (`checkFilesReadWhole`), here so that one check serves every
    /// located call (the walk's three ends all come through this function). h3-sdk-fix-10 (WA2, H3-D229): that check now
    /// covers the table of state files (`boundedStateFiles`) and the loose ref `HEAD` names, in `<C>` and in every
    /// admin folder, so a located call from a linked worktree sees the main worktree's and every sibling's state.
    /// h3-sdk-fix-10b (R10-FA, RR1-2): `ownAdmin` is the admin folder of the call's own linked worktree (`linkedWorktree`
    /// passes the folder it validated, `nil` for a call from the main worktree or a bare repository); the two reflog
    /// bounds of the table apply in `<C>` and in that folder only (`checkFilesReadWhole`).
    fileprivate static func checkCommonDirectoryChildren(_ common: String, ownAdmin: String? = nil)
        -> HostGitSDKRefusal?
    {
        for name in ["objects", "refs", "logs", "worktrees", "rr-cache", "lfs", "reftable", "info"] {
            let kind = entryKind(joined(common, name), followingLinks: false)
            guard kind == .missing || kind == .directory else { return .linkBelowRoot }
        }
        for name in ["packed-refs", "shallow", "HEAD", "config"] {
            let kind = entryKind(joined(common, name), followingLinks: false)
            guard kind == .missing || kind == .regular else { return .linkBelowRoot }
            if name == "HEAD", kind == .missing { return .linkBelowRoot }
        }
        return checkFilesReadWhole(common, ownAdmin: ownAdmin)
    }

    /// h3-sdk-fix-9 (S8-2; the app's Y6g-3 (a), H3-D169, widened): git reads these files WHOLE into memory before a call
    /// prints anything (`strbuf_read_file`, the config parser), so the runner's output limit and its time bound come
    /// too late for them. Each is looked at by `lstat` (no link followed, nothing opened, so a FIFO cannot hold the
    /// look): absent, or a regular file of at most its bound; a file over its bound refuses the call
    /// `.repositoryStateTooLarge`, any other kind `.linkBelowRoot` (as step 5a's kinds). One log line, no path:
    /// `hostgit.refused runner=sdk repo=<hash> code=repository-state-too-large what=<name>`.
    /// - `<C>/config` and `<C>/config.worktree` (the main worktree's `<G>`): `repositoryConfigLimit`, 1 MiB, the app's
    ///   `HostGitReadRepository.configLimit`.
    /// - `<C>/HEAD`: `adminFileLimit`.
    /// - every entry of `<C>/worktrees` (git lists them all for `worktree list` and for every verb that walks the
    ///   worktrees: `checkout`, `branch -d`, `gc`, `prune`, …), at most `maxAdminEntries` of them (more refuses
    ///   `.repositoryStateTooLarge`, `what=admin-entries`): a link refuses `.linkBelowRoot` (git follows it); a folder's
    ///   `gitdir`, `commondir` and `HEAD` at most `adminFileLimit`, `locked` at most `adminLockReasonLimit`,
    ///   `config.worktree` at most `repositoryConfigLimit` (this is also each linked worktree's `<G>`); any other kind of
    ///   entry is skipped (git skips it too: it reads `<entry>/gitdir`, which fails). An entry that is a folder which
    ///   cannot be opened for any reason but `ENOENT` refuses `.linkBelowRoot` (h3-sdk-fix-10, R9-3).
    /// h3-sdk-fix-10 (WA2; H3-D229, the owner's answer Q-A7 of 2026-11-26; the twin of the app's rounds 6j to 6l), each
    /// file below by `lstat` or `fstatat` with no link followed, absent or a regular file within its bound, else
    /// `.repositoryStateTooLarge` (`what=<relative path>`, `admin-<relative path>` in an admin folder) or, for any other
    /// kind (a FIFO, a device, a link), `.linkBelowRoot`; nothing is opened but the one-line `HEAD` files:
    /// - every file of `boundedStateFiles` (the pseudo-refs, `logs/HEAD`, `sequencer/todo`, the files of the rebase
    ///   folders, `info/grafts`, `logs/refs/stash` and `refs/stash` of `<C>` alone) in `<C>` (the main worktree's `<G>`)
    ///   AND in every admin folder (each linked worktree's `<G>`: git reads the siblings' files for `branch -D`, a
    ///   fetch into `refs/heads/` and a plain `fetch`); the folders `rebase-merge`, `rebase-apply`, `sequencer`, `logs`
    ///   and `info` must each be absent or a real directory;
    /// - the loose ref each `HEAD` (`<C>/HEAD` and every admin folder's) names, by the ref-name rule of `refNamed(by:)`
    ///   (a name failing it refuses `.linkBelowRoot`, a detached `HEAD` names none): `adminFileLimit` for the ref
    ///   (`what=head-ref`) and `stateListLimit` for its reflog (`what=head-reflog`), both below `<C>`.
    /// h3-sdk-fix-10b (R10-FA, RR1-2, the supervisor's ruling): the two REFLOG bounds (`logs/HEAD` at `headReflogLimit`
    /// and the reflog of the ref `HEAD` names at `stateListLimit`) apply in `<C>` and in the admin folder of the call's
    /// OWN worktree (`ownAdmin`) only, as the app's do; every other row applies in every admin folder as written, and
    /// a sibling's reflog keeps its kind rule (absent or a regular file). A sibling worktree's reflogs are not bounded;
    /// git was not seen to read them for the verbs measured (and the package never expires reflogs, so one long-lived
    /// lane over the bound would otherwise refuse every located call of the whole repository).
    /// h3-sdk-fix-10b (R10-FA, RR1-1): a reftable repository is refused `.reftable` before any bound and before the
    /// ref-name rule (`isReftableStub`, a `reftable` entry in `<C>`): the stub `HEAD` git writes there names
    /// `refs/heads/.invalid`, which the ref-name rule would refuse as a bad name. A linked worktree of a reftable
    /// repository is refused through `<C>`, which holds the same stub and `reftable/`, before any admin folder is read.
    /// The table is NOT a completeness proof: it lists the files measured on the gits tried or named by review. A file
    /// git reads whole that is not listed, a ref a verb names explicitly (other than the one `HEAD` names), and
    /// `rebase-apply`'s per-commit patch files (honestly large) are bounded by the call's time limit and the runner's
    /// output limits only. The owner knows and accepts this.
    /// Stated residual: a file that grows between this look and git's read (bounded by the runner's limits and time
    /// bound only), and the files the repository's `include.path` names, which only git resolves.
    fileprivate static func checkFilesReadWhole(_ common: String, ownAdmin: String? = nil) -> HostGitSDKRefusal? {
        func refuse(_ what: String) -> HostGitSDKRefusal {
            log(
                "hostgit.refused runner=sdk repo=\(repositoryHash(common)) code=repository-state-too-large what=\(what)",
                notice: true)
            return .repositoryStateTooLarge
        }
        for (name, limit) in [("config", repositoryConfigLimit), ("config.worktree", repositoryConfigLimit),
                              ("HEAD", adminFileLimit)] {
            switch sizeOfRegularFile(joined(common, name)) {
            case .missing: continue
            case .regular(let size): if size > limit { return refuse(name) }
            case .other: return .linkBelowRoot
            }
        }
        // h3-sdk-fix-10b (R10-FA, RR1-1): a reftable repository is `.reftable`, by the recognition `inspect` uses (the stub
        // `HEAD` or a `reftable` entry in `<C>`), before the ref-name rule below can call its stub a bad name.
        let mainHead = readHeadFile(at: joined(common, "HEAD"))
        if entryKind(joined(common, "reftable"), followingLinks: false) != .missing { return .reftable }
        if case .bytes(let head) = mainHead, isReftableStub(head) { return .reftable }
        // h3-sdk-fix-10 (WA2): the table in `<C>`; a folder component is looked at once, as itself (no link followed).
        var foldersSeen: [String] = []
        for file in boundedStateFiles {
            let name = file.path.joined(separator: "/")
            if file.path.count > 1, !foldersSeen.contains(file.path[0]) {
                foldersSeen.append(file.path[0])
                let kind = entryKind(joined(common, file.path[0]), followingLinks: false)
                guard kind == .missing || kind == .directory else { return .linkBelowRoot }
            }
            switch sizeOfRegularFile(file.path.reduce(common) { joined($0, $1) }) {
            case .missing: continue
            case .regular(let size): if size > file.limit { return refuse(name) }
            case .other: return .linkBelowRoot
            }
        }
        // h3-sdk-fix-10 (WA2): the loose ref `<C>/HEAD` names, and its reflog.
        func mainHeadRefusal() -> HostGitSDKRefusal? {
            switch mainHead {
            case .missing: return nil
            case .unreadable: return .linkBelowRoot
            case .tooLarge: return refuse("HEAD")
            case .bytes(let head):
                // `<C>`'s own reflog of the ref `HEAD` names is always bounded (the main worktree is read by every verb).
                switch namedRefHolds(head, common: common, boundReflog: true) {
                case .holds: return nil
                case .tooMany, .wrongKind: return .linkBelowRoot
                case .tooLarge(let name): return refuse(name)
                }
            }
        }
        if let refusal = mainHeadRefusal() { return refusal }
        let admin = joined(common, "worktrees")
        guard entryKind(admin, followingLinks: false) == .directory else { return nil }
        switch adminEntriesHold(admin, common: common, ownAdmin: ownAdmin) {
        case .holds: return nil
        case .tooMany: return refuse("admin-entries")
        case .tooLarge(let name): return refuse("admin-" + name)
        case .wrongKind: return .linkBelowRoot
        }
    }

    /// h3-sdk-fix-9 (S8-2): `<C>/config` and `<G>/config.worktree` at most (the app's
    /// `HostGitReadRepository.configLimit`, `1 << 20`; the same constant).
    static let repositoryConfigLimit = 1 << 20
    /// h3-sdk-fix-9 (S8-2): a one-line file git writes in the common directory or an admin folder (`HEAD`, `gitdir`,
    /// `commondir`) at most. git writes `ref: refs/heads/<name>`, an object id, a path (`PATH_MAX`, 4096 on Linux and
    /// 1024 on macOS) or `../..`, each with a line end: 8 KiB is twice the longest.
    static let adminFileLimit = 8 << 10
    /// h3-sdk-fix-9 (S8-2): an admin folder's `locked` (the free text of `worktree lock --reason`; the package's own
    /// reasons are one short line) at most.
    static let adminLockReasonLimit = 64 << 10
    /// h3-sdk-fix-9 (S8-2): the entries of `<C>/worktrees` looked at, at most (one per linked worktree; the package's
    /// lanes make a few dozen); more refuses rather than leaving some unlooked at.
    static let maxAdminEntries = 4096
    /// h3-sdk-fix-10 (WA2, H3-D229): the most a state file that holds one line per commit, per fetched ref or per parent
    /// (`sequencer/todo`, `rebase-merge/{git-rebase-todo,done}`, `MERGE_HEAD`, `FETCH_HEAD`) or a branch's reflog may hold:
    /// 64 MiB, the app's `reflogLimit` (200,000 commits of a todo list or more).
    static let stateListLimit = 64 << 20
    /// h3-sdk-fix-10 (WA2, H3-D229): the most `logs/HEAD` and `<C>/logs/refs/stash` may hold: 16 MiB, the app's
    /// `headReflogLimit` (about 100,000 entries; git reads a HEAD reflog backwards and a file with no line break costs
    /// quadratic time, measured: facts2 B(1)).
    static let headReflogLimit = 16 << 20

    /// h3-sdk-fix-10 (WA2, H3-D229; the twin of the app's `boundedGitStateFiles`, `otherWorktreeRebaseFiles`,
    /// `boundedCommonStateFiles` of rounds 6j to 6l, in ONE table): the files git reads whole or line by line in a
    /// `<G>` (the main worktree's `<C>` and every admin folder), each with its bound; `mainOnly` entries live in `<C>`
    /// only (`info/grafts`, and the shared `logs/refs/stash` and `refs/stash`). One-line files are `adminFileLimit`
    /// (8 KiB; the app's 4096), the lists `stateListLimit`, `logs/HEAD` and `logs/refs/stash` `headReflogLimit`,
    /// `rebase-merge/update-refs` (one line per branch the rebase updates) and `info/grafts` `repositoryConfigLimit`.
    /// `rebase-apply`'s per-commit patch files are NOT bounded (honestly large). The table is a table by measurement,
    /// not a completeness proof: the strategy files of `rebase-merge/` were not measured and are bounded because they
    /// are one line anyway. ONE switch: `checkFilesReadWhole` and `adminEntriesHold` read this literal and nothing else.
    /// h3-sdk-fix-10b (R10-FA, RR1-2): the rows under `logs/` (`isReflogRow`) are bounded in `<C>` and in the call's own
    /// admin folder only; in a sibling admin folder they keep the kind rule and have no size bound.
    fileprivate static let boundedStateFiles: [(path: [String], limit: Int, mainOnly: Bool)] = [
        (["CHERRY_PICK_HEAD"], adminFileLimit, false),
        (["REVERT_HEAD"], adminFileLimit, false),
        (["REBASE_HEAD"], adminFileLimit, false),
        (["ORIG_HEAD"], adminFileLimit, false),
        (["AUTO_MERGE"], adminFileLimit, false),
        (["BISECT_START"], adminFileLimit, false),
        (["MERGE_HEAD"], stateListLimit, false),
        (["FETCH_HEAD"], stateListLimit, false),
        (["logs", "HEAD"], headReflogLimit, false),
        (["logs", "refs", "stash"], headReflogLimit, true),
        // h3-sdk-fix-10b (R10-FA, RR1-3): the loose ref `refs/stash` (one line; the app bounds it too), `<C>` only.
        (["refs", "stash"], adminFileLimit, true),
        (["sequencer", "todo"], stateListLimit, false),
        (["rebase-merge", "git-rebase-todo"], stateListLimit, false),
        (["rebase-merge", "done"], stateListLimit, false),
        (["rebase-merge", "update-refs"], repositoryConfigLimit, false),
        (["rebase-merge", "head-name"], adminFileLimit, false),
        (["rebase-merge", "onto"], adminFileLimit, false),
        (["rebase-merge", "head"], adminFileLimit, false),
        (["rebase-merge", "orig-head"], adminFileLimit, false),
        (["rebase-merge", "autostash"], adminFileLimit, false),
        (["rebase-merge", "strategy"], adminFileLimit, false),
        (["rebase-merge", "strategy_opts"], adminFileLimit, false),
        (["rebase-merge", "allow_rerere_autoupdate"], adminFileLimit, false),
        (["rebase-merge", "gpg_sign_opt"], adminFileLimit, false),
        (["rebase-apply", "head-name"], adminFileLimit, false),
        (["rebase-apply", "onto"], adminFileLimit, false),
        (["rebase-apply", "orig-head"], adminFileLimit, false),
        (["rebase-apply", "autostash"], adminFileLimit, false),
        (["info", "grafts"], repositoryConfigLimit, true),
    ]

    /// h3-sdk-fix-10b (R10-FA, RR1-2): whether a row of `boundedStateFiles` is a reflog (`logs/HEAD`, `logs/refs/stash`):
    /// its size bound applies in `<C>` and in the call's own admin folder, not in a sibling's.
    fileprivate static func isReflogRow(_ path: [String]) -> Bool { path.first == "logs" }

    /// h3-sdk-fix-10b (R10-FA, RR1-1): whether the `HEAD` content `head` is the stub git writes in a reftable repository
    /// (`reftableHeadStub`), trailing line ends dropped as `readPointer` drops them: the recognition `inspect` uses.
    fileprivate static func isReftableStub(_ head: [UInt8]) -> Bool {
        var end = head.count
        while end > 0, head[end - 1] == 0x0A || head[end - 1] == 0x0D { end -= 1 }
        return head[..<end].elementsEqual(WrittenNames.reftableHeadStub.utf8)
    }

    /// What a `HEAD` file holds, read without blocking and at most `adminFileLimit + 1` bytes.
    fileprivate enum HeadContent { case missing, unreadable, tooLarge, bytes([UInt8]) }

    /// What a `HEAD` file's content names: nothing (a detached `HEAD`), a ref by its name below `<C>` (`refs/...`), or
    /// something the ref-name rule refuses.
    fileprivate enum HeadNaming { case detached, invalid, ref(String) }

    /// The file `path` (a `HEAD`), nothing followed and nothing blocking: `.missing` when absent, `.unreadable` for any
    /// other kind or a read error, `.tooLarge` over `adminFileLimit`.
    fileprivate static func readHeadFile(at path: String) -> HeadContent {
        #if os(Windows)
        switch sizeOfRegularFile(path) {
        case .missing: return .missing
        case .other: return .unreadable
        case .regular(let size):
            if size > adminFileLimit { return .tooLarge }
            guard let bytes = readSmallRegularFile(path, limit: adminFileLimit) else { return .unreadable }
            return .bytes(bytes)
        }
        #else
        return readHeadFile(path, below: nil)
        #endif
    }

    #if !os(Windows)
    /// `name` opened `O_NOFOLLOW | O_NONBLOCK` (below `directory` by `openat` when given, else by path), its kind
    /// confirmed by `fstat` of that same descriptor (a FIFO or a device swapped in meanwhile is `.unreadable`, never
    /// read), then read to its end and at most `adminFileLimit + 1` bytes.
    fileprivate static func readHeadFile(_ name: String, below directory: Int32?) -> HeadContent {
        let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        var descriptor: Int32
        repeat {
            if let directory { descriptor = openat(directory, name, flags) } else { descriptor = open(name, flags) }
        } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else { return errno == ENOENT || errno == ENOTDIR ? .missing : .unreadable }
        defer { _ = close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, UInt32(info.st_mode) & UInt32(S_IFMT) == UInt32(S_IFREG) else {
            return .unreadable
        }
        guard Int(info.st_size) <= adminFileLimit else { return .tooLarge }
        var bytes = [UInt8](repeating: 0, count: adminFileLimit + 1)
        var total = 0
        while total <= adminFileLimit {
            let count = bytes.withUnsafeMutableBytes { buffer in
                read(descriptor, buffer.baseAddress! + total, adminFileLimit + 1 - total)
            }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return .unreadable }
            if count == 0 { break }
            total += count
        }
        guard total <= adminFileLimit else { return .tooLarge }
        return .bytes(Array(bytes[..<total]))
    }
    #endif

    /// The ref a `HEAD` names, as git reads it (`parse_loose_ref_contents`): `ref:`, then spaces and tabs, then the name up
    /// to the first line end, trailing spaces and tabs dropped. The name must start with `refs/`, hold no NUL and no
    /// `\`, no empty component, no component that starts with `.` (so no `..`) or ends with `.lock`, and be at most 4096
    /// bytes and valid UTF-8, else `.invalid` (a looser form than git's `check_refname_format`: it stops what could
    /// name a file elsewhere or one git would not take as a ref). Content that does not start with `ref:` (an object
    /// id) names no ref. h3-sdk-fix-10 (WA2, H3-D229).
    fileprivate static func refNamed(by head: [UInt8]) -> HeadNaming {
        let prefix = Array("ref:".utf8)
        guard head.starts(with: prefix) else { return .detached }
        var start = prefix.count
        while start < head.count, head[start] == 0x20 || head[start] == 0x09 { start += 1 }
        var end = start
        while end < head.count, head[end] != 0x0A, head[end] != 0x0D { end += 1 }
        while end > start, head[end - 1] == 0x20 || head[end - 1] == 0x09 { end -= 1 }
        let name = Array(head[start..<end])
        guard !name.isEmpty, name.count <= 4096, name.starts(with: Array("refs/".utf8)), !name.contains(0),
            !name.contains(0x5C)
        else { return .invalid }
        for component in name.split(separator: HydrangeaPathBytes.slash, omittingEmptySubsequences: false) {
            if component.isEmpty || component.first == 0x2E { return .invalid }
            if component.count >= 5, component.suffix(5).elementsEqual(".lock".utf8) { return .invalid }
        }
        guard let text = HydrangeaPathBytes.string(name) else { return .invalid }
        return .ref(text)
    }

    /// The loose ref the `HEAD` content `head` names and its reflog, below `common`: `.holds` for a detached `HEAD` or
    /// when each is absent or a regular file within its bound (`adminFileLimit` for the ref, `what=head-ref`;
    /// `stateListLimit` for the reflog, `what=head-reflog`); `.tooLarge(what)` over a bound; `.wrongKind` for a name the
    /// ref-name rule refuses or a ref or reflog of another kind (by `lstat`, nothing opened). h3-sdk-fix-10b (R10-FA,
    /// RR1-2): with `boundReflog` false (the head of a SIBLING admin folder) the reflog keeps its kind rule but has no
    /// size bound; the ref's own bound applies either way.
    fileprivate static func namedRefHolds(_ head: [UInt8], common: String, boundReflog: Bool) -> AdminEntries {
        switch refNamed(by: head) {
        case .detached: return .holds
        case .invalid: return .wrongKind
        case .ref(let name):
            switch sizeOfRegularFile(joined(common, name)) {
            case .missing: break
            case .regular(let size): if size > adminFileLimit { return .tooLarge("head-ref") }
            case .other: return .wrongKind
            }
            switch sizeOfRegularFile(joined(common, "logs/" + name)) {
            case .missing: break
            case .regular(let size): if boundReflog, size > stateListLimit { return .tooLarge("head-reflog") }
            case .other: return .wrongKind
            }
            return .holds
        }
    }

    fileprivate enum FileSize { case missing, regular(Int), other }

    /// The kind and size of `path` by `lstat` (no link followed, nothing opened).
    fileprivate static func sizeOfRegularFile(_ path: String) -> FileSize {
        #if os(Windows)
        switch entryKind(path, followingLinks: false) {
        case .missing: return .missing
        case .regular:
            let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber
            return .regular(size?.intValue ?? Int.max)
        default: return .other
        }
        #else
        var info = stat()
        guard Foundation.lstat(path, &info) == 0 else { return errno == ENOENT || errno == ENOTDIR ? .missing : .other }
        guard UInt32(info.st_mode) & UInt32(S_IFMT) == UInt32(S_IFREG) else { return .other }
        return .regular(Int(info.st_size))
        #endif
    }

    fileprivate enum AdminEntries { case holds, tooMany, tooLarge(String), wrongKind }

    #if !os(Windows)
    /// h3-sdk-fix-10 (WA2, H3-D229): the files of `boundedStateFiles` that are not `mainOnly`, in the admin folder open
    /// as `child`: each by `fstatat` without following (nothing opened), absent or a regular file within its bound. A
    /// folder component (`rebase-merge`, `rebase-apply`, `sequencer`, `logs`) is opened below `child` with
    /// `openat(O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK)`: absent (`ENOENT`) skips that folder's files; a link
    /// (`ELOOP`), a file (`ENOTDIR`) or any other failure is `.wrongKind`, as is a file of another kind (a FIFO, a
    /// device, a link). `.tooLarge(<relative path>)` over a bound. h3-sdk-fix-10b (R10-FA, RR1-2): `boundReflogs` is
    /// true for the admin folder of the call's own worktree and false for a sibling's: the reflog rows
    /// (`isReflogRow`) then keep the kind rule and are not size-bounded.
    fileprivate static func adminStateFilesHold(_ child: Int32, boundReflogs: Bool) -> AdminEntries {
        typealias StateFile = (path: [String], limit: Int, mainOnly: Bool)
        func hold(_ directory: Int32, _ file: StateFile, below depth: Int) -> AdminEntries? {
            var info = stat()
            guard fstatat(directory, file.path.dropFirst(depth).joined(separator: "/"), &info, AT_SYMLINK_NOFOLLOW) == 0
            else { return errno == ENOENT || errno == ENOTDIR ? nil : .wrongKind }
            guard UInt32(info.st_mode) & UInt32(S_IFMT) == UInt32(S_IFREG) else { return .wrongKind }
            if Int(info.st_size) > file.limit, boundReflogs || !isReflogRow(file.path) {
                return .tooLarge(file.path.joined(separator: "/"))
            }
            return nil
        }
        let table = boundedStateFiles.filter { !$0.mainOnly }
        for file in table where file.path.count == 1 {
            if let outcome = hold(child, file, below: 0) { return outcome }
        }
        var folders: [String] = []
        for file in table where file.path.count > 1 && !folders.contains(file.path[0]) { folders.append(file.path[0]) }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        for folder in folders {
            var inside: Int32
            repeat { inside = openat(child, folder, flags) } while inside < 0 && errno == EINTR
            guard inside >= 0 else {
                if errno == ENOENT { continue }
                return .wrongKind
            }
            defer { _ = close(inside) }
            for file in table where file.path.count > 1 && file.path[0] == folder {
                if let outcome = hold(inside, file, below: 1) { return outcome }
            }
        }
        return .holds
    }
    #endif

    /// `<C>/worktrees` (`admin`, already seen to be a real directory; `common` is `<C>`): read once through a descriptor
    /// opened `O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK`, stopping past `maxAdminEntries`; each entry looked at by `fstatat`
    /// without following, each folder's files by `fstatat` below a descriptor opened the same way. Names are taken as
    /// bytes (an admin folder is named after its worktree, any name the volume holds). A folder that is gone meanwhile
    /// (`ENOENT`) is skipped, as git skips it; one that cannot be opened for any other reason refuses (`.wrongKind`,
    /// h3-sdk-fix-10, R9-3). h3-sdk-fix-10 (WA2, H3-D229): in each folder also the non-`mainOnly` files of
    /// `boundedStateFiles` (`adminStateFilesHold`) and the loose ref the folder's `HEAD` names (`namedRefHolds`, below
    /// `common`; `.tooLarge("head-ref")` and `.tooLarge("head-reflog")` become `admin-head-ref` and `admin-head-reflog`).
    /// h3-sdk-fix-10b (R10-FA, RR1-2): `ownAdmin` is the call's own admin folder (nil from the main worktree or a bare
    /// repository). The entry whose name is `ownAdmin`'s last component, compared as a folding volume compares names
    /// (`HydrangeaPathBytes.sameFolded`: letter case and normalisation folded, so an entry that could be the same folder
    /// on such a volume counts as own, the stricter side), has its reflogs bounded; a sibling's are not. A sibling
    /// worktree's reflogs are not bounded; git was not seen to read them for the verbs measured.
    fileprivate static func adminEntriesHold(_ admin: String, common: String, ownAdmin: String?) -> AdminEntries {
        let files: [(name: String, limit: Int)] = [
            ("gitdir", adminFileLimit), ("commondir", adminFileLimit), ("HEAD", adminFileLimit),
            ("locked", adminLockReasonLimit), ("config.worktree", repositoryConfigLimit),
        ]
        let ownName = ownAdmin.map { lastComponent(of: $0) }
        func isOwn(_ entry: String) -> Bool {
            guard let ownName else { return false }
            return HydrangeaPathBytes.sameFolded(entry, ownName)
        }
        #if os(Windows)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: admin) else { return .wrongKind }
        guard names.count <= maxAdminEntries else { return .tooMany }
        for name in names {
            let entry = joined(admin, name)
            switch entryKind(entry, followingLinks: false) {
            case .link: return .wrongKind
            case .directory: break
            default: continue
            }
            for file in files {
                switch sizeOfRegularFile(joined(entry, file.name)) {
                case .missing: continue
                case .regular(let size): if size > file.limit { return .tooLarge(file.name) }
                case .other: return .wrongKind
                }
            }
            let own = isOwn(name)
            for file in boundedStateFiles where !file.mainOnly {
                if file.path.count > 1 {
                    let kind = entryKind(joined(entry, file.path[0]), followingLinks: false)
                    guard kind == .missing || kind == .directory else { return .wrongKind }
                }
                switch sizeOfRegularFile(file.path.reduce(entry) { joined($0, $1) }) {
                case .missing: continue
                case .regular(let size):
                    if size > file.limit, own || !isReflogRow(file.path) {
                        return .tooLarge(file.path.joined(separator: "/"))
                    }
                case .other: return .wrongKind
                }
            }
            switch readHeadFile(at: joined(entry, "HEAD")) {
            case .missing: break
            case .unreadable: return .wrongKind
            case .tooLarge: return .tooLarge("HEAD")
            case .bytes(let head):
                let outcome = namedRefHolds(head, common: common, boundReflog: own)
                if case .holds = outcome { break }
                return outcome
            }
        }
        return .holds
        #else
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        var descriptor: Int32
        repeat { descriptor = open(admin, flags) } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else { return .wrongKind }
        guard let stream = fdopendir(descriptor) else {
            _ = close(descriptor)
            return .wrongKind
        }
        defer { _ = closedir(stream) }
        let directory = dirfd(stream)
        var count = 0
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                if errno != 0 { return .wrongKind }
                break
            }
            let outcome: AdminEntries? = withUnsafePointer(to: &item.pointee.d_name) { tuple in
                let name = UnsafeRawPointer(tuple).assumingMemoryBound(to: CChar.self)
                if strcmp(name, ".") == 0 || strcmp(name, "..") == 0 { return nil }
                count += 1
                if count > maxAdminEntries { return .tooMany }
                var info = stat()
                guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    return errno == ENOENT ? nil : .wrongKind
                }
                switch UInt32(info.st_mode) & UInt32(S_IFMT) {
                case UInt32(S_IFLNK): return .wrongKind
                case UInt32(S_IFDIR): break
                default: return nil
                }
                var child: Int32
                repeat { child = openat(directory, name, flags) } while child < 0 && errno == EINTR
                guard child >= 0 else { return errno == ENOENT ? nil : .wrongKind }
                defer { _ = close(child) }
                for file in files {
                    var fileInfo = stat()
                    guard fstatat(child, file.name, &fileInfo, AT_SYMLINK_NOFOLLOW) == 0 else {
                        if errno == ENOENT { continue }
                        return .wrongKind
                    }
                    guard UInt32(fileInfo.st_mode) & UInt32(S_IFMT) == UInt32(S_IFREG) else { return .wrongKind }
                    if Int(fileInfo.st_size) > file.limit { return .tooLarge(file.name) }
                }
                // h3-sdk-fix-10 (WA2): the table of state files, then the loose ref this folder's `HEAD` names.
                let own = isOwn(String(cString: name))
                let table = adminStateFilesHold(child, boundReflogs: own)
                if case .holds = table {} else { return table }
                switch readHeadFile("HEAD", below: child) {
                case .missing: return nil
                case .unreadable: return .wrongKind
                case .tooLarge: return .tooLarge("HEAD")
                case .bytes(let head):
                    let named = namedRefHolds(head, common: common, boundReflog: own)
                    if case .holds = named { return nil }
                    return named
                }
            }
            if let outcome { return outcome }
        }
        return .holds
        #endif
    }

    // MARK: Entries

    fileprivate enum EntryKind { case missing, directory, regular, link, other }

    fileprivate static func entryKind(_ path: String, followingLinks: Bool) -> EntryKind {
        #if os(Windows)
        let manager = FileManager.default
        guard let attributes = try? manager.attributesOfItem(atPath: path),
            let type = attributes[.type] as? FileAttributeType
        else { return .missing }
        if type == .typeSymbolicLink {
            guard followingLinks else { return .link }
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: path, isDirectory: &isDirectory) else { return .missing }
            return isDirectory.boolValue ? .directory : .regular
        }
        if type == .typeDirectory { return .directory }
        if type == .typeRegular { return .regular }
        return .other
        #else
        var info = stat()
        let status: Int32
        if followingLinks {
            status = stat(path, &info)
        } else {
            status = Foundation.lstat(path, &info)
        }
        guard status == 0 else { return .missing }
        switch UInt32(info.st_mode) & UInt32(S_IFMT) {
        case UInt32(S_IFDIR): return .directory
        case UInt32(S_IFREG): return .regular
        case UInt32(S_IFLNK): return .link
        default: return .other
        }
        #endif
    }

    /// A regular file of at most 4096 bytes, opened without following a link and without blocking on a FIFO.
    fileprivate static func readSmallRegularFile(_ path: String, limit: Int = 4096) -> [UInt8]? {
        #if os(Windows)
        guard entryKind(path, followingLinks: false) == .regular,
            let data = FileManager.default.contents(atPath: path), data.count <= limit
        else { return nil }
        return [UInt8](data)
        #else
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { _ = close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, UInt32(info.st_mode) & UInt32(S_IFMT) == UInt32(S_IFREG),
            Int(info.st_size) <= limit
        else { return nil }
        var bytes = [UInt8](repeating: 0, count: limit + 1)
        var total = 0
        while total <= limit {
            let count = bytes.withUnsafeMutableBytes { buffer in
                read(descriptor, buffer.baseAddress! + total, limit + 1 - total)
            }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { break }
            total += count
        }
        guard total <= limit else { return nil }
        return Array(bytes[..<total])
        #endif
    }
}

/// The SDK's version cache (section 4.2): `git version` once per executable identity (realpath, device, inode, size,
/// modification time), with Apple's `/usr/bin/git` shim resolved to the real program by `xcrun --find git`, keyed by the
/// target of `/var/db/xcode_select_link` and `DEVELOPER_DIR` (section 3.4). An unknown version is logged, never refused
/// (H3-D54).
package final class HostGitSDKVersionCache: @unchecked Sendable {
    /// Runs `executable arguments` in `cwd` with `environment` and at most `timeout`; its standard output on exit 0,
    /// else nil.
    package typealias Probe = @Sendable (
        _ executable: String, _ arguments: [String], _ environment: [String: String], _ cwd: String,
        _ timeout: TimeInterval
    ) async -> String?

    package static let shared = HostGitSDKVersionCache()
    /// The probe's bound (step 0: a shim that sleeps would otherwise hang it).
    package static let versionProbeTimeout: TimeInterval = 10

    private struct Identity: Hashable {
        let path: String
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let modified: Int64
        let modifiedNanoseconds: Int64
    }

    private struct ShimKey: Hashable {
        let selection: String
        let developerDirectory: String
    }

    private let probe: Probe
    private let sink: @Sendable (String) -> Void
    private let lock = NSLock()
    private var versions: [Identity: String?] = [:]
    private var shims: [ShimKey: String] = [:]

    /// `probe` and `log` are seams for tests; the defaults spawn the program and write to the `hostgit` category.
    package init(probe: Probe? = nil, log: (@Sendable (String) -> Void)? = nil) {
        self.probe = probe ?? HostGitSDKVersionCache.spawnProbe
        self.sink = log ?? { HostGitHardening.log($0) }
    }

    /// The program to spawn for a resolved `git` and its version (`major.minor.patch`, nil when unknown). Nil when Apple's
    /// shim cannot be resolved (no developer tools): the runner then reports today's spawn failure.
    package func resolve(_ path: String, inheritedEnvironment: [String: String]) async
        -> (path: String, version: String?)?
    {
        var program = HostGitHardening.canonicalPath(path) ?? path
        #if os(macOS)
        if program == "/usr/bin/git" || path == "/usr/bin/git" {
            guard let real = await appleGit(inheritedEnvironment: inheritedEnvironment) else { return nil }
            program = HostGitHardening.canonicalPath(real) ?? real
        }
        #endif
        guard let identity = Self.identity(of: program) else { return (program, nil) }
        if let known = lock.withLock({ versions[identity] }) { return (program, known) }
        let output = await probe(
            program, ["version"], Self.probeEnvironment(inheritedEnvironment), Self.emptyDirectory(),
            Self.versionProbeTimeout)
        let parsed = HostGitHardening.parsedVersion(output.map { $0.hasPrefix("git version") ? $0 : "" })
        let version = parsed.map { "\($0.major).\($0.minor).\($0.patch)" }
        let isNew = lock.withLock { () -> Bool in
            guard versions[identity] == nil else { return false }
            versions[identity] = .some(version)
            return true
        }
        if isNew { sink(Self.executableLine(program: program, output: output, parsed: parsed)) }
        return (program, version)
    }

    /// LOG1.
    private static func executableLine(
        program: String, output: String?, parsed: (major: Int, minor: Int, patch: Int)?
    ) -> String {
        let kind: String
        if output?.contains("Apple Git") == true || program.hasPrefix("/Library/Developer/")
            || program.contains(".app/Contents/Developer/")
        {
            kind = "apple"
        } else if program.hasPrefix("/opt/homebrew/") || program.contains("/Cellar/")
            || program.hasPrefix("/home/linuxbrew/")
        {
            kind = "homebrew"
        } else {
            kind = "other"
        }
        let version = parsed.map { "\($0.major).\($0.minor).\($0.patch)" } ?? "unknown"
        let within = parsed.map { $0.major < 2 || ($0.major == 2 && $0.minor <= 56) } ?? false
        let hooks: String
        if let parsed, parsed.major == 2, parsed.minor < 54 {
            hooks = "none"
        } else if let parsed, parsed.major == 2, parsed.minor == 54 {
            hooks = "per-name"
        } else {
            hooks = "pinned"
        }
        return "hostgit.executable runner=sdk kind=\(kind) version=\(version) ceiling=\(within ? "within" : "above") "
            + "hooks=\(hooks)"
    }

    #if os(macOS)
    /// `xcrun --find git`, re-run when the developer-directory selection changes (section 3.4, S1).
    private func appleGit(inheritedEnvironment: [String: String]) async -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = readlink("/var/db/xcode_select_link", &buffer, buffer.count - 1)
        let selection = length > 0
            ? String(decoding: buffer[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self) : ""
        let developerDirectory = inheritedEnvironment["DEVELOPER_DIR"] ?? ""
        let key = ShimKey(selection: selection, developerDirectory: developerDirectory)
        if let known = lock.withLock({ shims[key] }) { return known }
        var environment = Self.probeEnvironment(inheritedEnvironment)
        if !developerDirectory.isEmpty { environment["DEVELOPER_DIR"] = developerDirectory }
        guard let output = await probe(
            "/usr/bin/xcrun", ["--find", "git"], environment, Self.emptyDirectory(), Self.versionProbeTimeout)
        else { return nil }
        let found = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard found.hasPrefix("/"), found != "/usr/bin/git", FileManager.default.isExecutableFile(atPath: found)
        else { return nil }
        lock.withLock { shims[key] = found }
        return found
    }
    #endif

    private static func identity(of path: String) -> Identity? {
        #if os(Windows)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return Identity(
            path: path, device: 0, inode: inode, size: size, modified: Int64(modified),
            modifiedNanoseconds: Int64((modified - modified.rounded(.down)) * 1_000_000_000))
        #else
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        #if canImport(Darwin)
        let seconds = Int64(info.st_mtimespec.tv_sec)
        let nanoseconds = Int64(info.st_mtimespec.tv_nsec)
        #else
        let seconds = Int64(info.st_mtim.tv_sec)
        let nanoseconds = Int64(info.st_mtim.tv_nsec)
        #endif
        return Identity(
            path: path, device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(info.st_ino),
            size: Int64(info.st_size), modified: seconds, modifiedNanoseconds: nanoseconds)
        #endif
    }

    /// The locked environment, with no system or global config and no repository (section 3.4).
    package static func probeEnvironment(_ inherited: [String: String]) -> [String: String] {
        var environment: [String: String] = [:]
        for key in ["PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "SystemRoot", "TEMP", "TMP"] {
            if let value = inherited[key] { environment[key] = value }
        }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        #if os(Windows)
        environment["GIT_CONFIG_GLOBAL"] = "NUL"
        #else
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        #endif
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_PAGER"] = "cat"
        environment["GIT_ASKPASS"] = ""
        environment["GIT_ALLOW_PROTOCOL"] = ""
        return environment
    }

    /// `<NSTemporaryDirectory()>/hydrangea-hostgit-empty`.
    package static var emptyDirectoryPath: String {
        (NSTemporaryDirectory() as NSString).appendingPathComponent("hydrangea-hostgit-empty")
    }

    /// The app-owned empty working directory of the probes and the listings, created mode 0700.
    package static func emptyDirectory() -> String {
        let path = emptyDirectoryPath
        try? FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return path
    }

    /// The default probe: one child on the runner's own spawn path (`GitRunner.runProbeChild`, h3-sdk-fix-7), so the
    /// runner's spawn rule applies to the version probe, `xcrun --find git` and the user listing as well (the default
    /// action for SIGTERM, SIGINT, SIGHUP, SIGQUIT and SIGPIPE, an empty signal mask, its own process group). Its exit is
    /// noticed by the runner's waiter (`theUsersListingReturnsAsSoonAsGitExits` pins the latency int-4's F6 fixed). Its
    /// standard output on exit 0 within `timeout`; nil otherwise, the child terminated at `timeout` (as before).
    private static let spawnProbe: Probe = { executable, arguments, environment, cwd, timeout in
        await GitRunner.runProbeChild(
            executable: executable, arguments: arguments, environment: environment, cwd: cwd, timeout: timeout)
    }
}

extension HostGitSDKVersionCache {
    /// The bound of the listing of the user's own configuration (h3-sdk-fix-6-r2): it reads a few small files; before,
    /// it ran with the builder's 300 s and a FIFO the repository's config included held every profiled call that long.
    static let userListingTimeout: TimeInterval = 30
    static let userListingArguments = [
        "--no-pager", "config", "--show-scope", "--show-origin", "--includes", "--null", "--list",
    ]

    /// h3-sdk-fix-6-r2 (review sdk-3 F-4 (a)): the builder's listing of the user's system and global entries, run
    /// OUTSIDE the repository: started in the package's empty folder, `GIT_DIR` the call's real git directory (so the
    /// user's own `includeIf "gitdir:…"` and `"onbranch:…"` are evaluated for this repository, as the user's git does
    /// there) and `GIT_COMMON_DIR` `listingCommon`, a package-owned folder holding only empty `objects` and `refs` (so
    /// git's local file is `<listingCommon>/config`, which does not exist: the repository's `<C>/config` and every file it
    /// includes are never opened). E (2.47.3): with `include.path` naming a FIFO in `<C>/config` the old listing (run in
    /// `C`) hung; this one returned at once, with the same `system`/`global` entries, the user's `include.path`,
    /// `includeIf "gitdir:…"` and `"onbranch:…"` included. Differs on purpose: `includeIf "hasconfig:remote.*.url:…"`
    /// no longer sees the repository's remotes (an agent writes them), so such a section is never followed.
    ///
    /// What of the repository git still opens: `G` itself, `<G>/HEAD` (always) and, for a linked worktree, its
    /// `commondir` (E: a FIFO at either hung this listing too). They are looked at first, without following a link
    /// (`userListingLocationHolds`); a swap between that look and git's open is bounded by `userListingTimeout`. The
    /// environment: the inherited one less what never reaches git (as for every call: `absentKeys`, the caller-config
    /// variables, `GIT_TEST_*`), the user's own `HOME`/`XDG_CONFIG_HOME`/`GIT_CONFIG_GLOBAL`/`GIT_CONFIG_SYSTEM`/
    /// `GIT_CONFIG_NOSYSTEM` kept (or the caller's, the tests' fixture), and the location keys locked. Nil when
    /// `userListingLocationHolds` refuses, git cannot be found, or the listing fails or times out (the profile is then
    /// unavailable, as before).
    ///
    /// h3-sdk-fix-7 (B-9): `git --no-pager` (`userListingArguments`). git reads the pager setting, with includes, before
    /// the listing's own scope takes effect; `GIT_COMMON_DIR` already keeps `<C>/config` out, so this is belt and braces.
    /// The listing does not go through `prepare`, so it carries the flag itself.
    static func userListing(
        git: String, gitDirectory: String, commonDirectory: String, listingCommon: String,
        callerEnvironment: [String: String]
    ) async -> String? {
        guard HostGitHardening.userListingLocationHolds(gitDirectory: gitDirectory, commonDirectory: commonDirectory)
        else { return nil }
        let inherited = ProcessInfo.processInfo.environment
        let directory = emptyDirectory()
        let searchPath = HostGitHardening.filteredSearchPath(inherited["PATH"], cwd: directory)
        var program = git
        if !HostGitHardening.isAbsolutePath(git) {
            guard let found = HostGitHardening.locate(git, in: searchPath) else { return nil }
            program = found
        }
        guard let resolved = await shared.resolve(program, inheritedEnvironment: inherited) else { return nil }
        let environment = HostGitHardening.userListingEnvironment(
            inherited: inherited, caller: callerEnvironment, gitDirectory: gitDirectory, listingCommon: listingCommon,
            searchPath: searchPath)
        return await spawnProbe(resolved.path, userListingArguments, environment, directory, userListingTimeout)
    }
}

extension HostGitHardening {
    /// h3-sdk-fix-6-r2: what the user listing's git opens of the repository, looked at without following a link: `G` a
    /// real directory, `<G>/HEAD` a regular file and, when `G` is not `C`, `<G>/commondir` and `<G>/gitdir` regular files
    /// or absent. A FIFO there would hold the listing until its timeout.
    static func userListingLocationHolds(gitDirectory: String, commonDirectory: String) -> Bool {
        guard entryKind(gitDirectory, followingLinks: false) == .directory,
            entryKind(joined(gitDirectory, "HEAD"), followingLinks: false) == .regular
        else { return false }
        guard !WrittenNames.sameBytes(gitDirectory, commonDirectory) else { return true }
        return ["commondir", "gitdir"].allSatisfy { name in
            let kind = entryKind(joined(gitDirectory, name), followingLinks: false)
            return kind == .regular || kind == .missing
        }
    }

    /// h3-sdk-fix-6-r2: the user listing's environment (`HostGitSDKVersionCache.userListing`).
    static func userListingEnvironment(
        inherited: [String: String], caller: [String: String], gitDirectory: String, listingCommon: String,
        searchPath: [String]
    ) -> [String: String] {
        var environment = inherited
        for key in environment.keys where removedFromInherited(key) { environment[key] = nil }
        for (key, value) in caller { environment[key] = value }
        for key in absentKeys { environment[key] = nil }
        for key in environment.keys
        where key.hasPrefix("GIT_TEST_") || key.hasPrefix("GIT_CONFIG_KEY_") || key.hasPrefix("GIT_CONFIG_VALUE_") {
            environment[key] = nil
        }
        for key in ["GIT_CONFIG_COUNT", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY"] { environment[key] = nil }
        let locked: [String: String] = [
            "GIT_DIR": gitDirectory, "GIT_COMMON_DIR": listingCommon, "GIT_IMPLICIT_WORK_TREE": "0",
            "GIT_NO_REPLACE_OBJECTS": "1", "GIT_NO_LAZY_FETCH": "1", "GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0",
            "GIT_PAGER": "cat", "GIT_ASKPASS": "", "GIT_ALLOW_PROTOCOL": "",
            "PATH": searchPath.joined(separator: String(searchPathSeparator)),
        ]
        for (key, value) in locked { environment[key] = value }
        // h3-sdk-fix-8 (S7-4, H3-D168): trace2 off, locked like the location keys. `GIT_COMMON_DIR` already keeps the
        // repository's config out of trace2's early read; this keeps the listing to what git lists by scope.
        for (key, value) in trace2Disabled { environment[key] = value }
        return environment
    }
}

/// The class of a git call (section 3.3), as the SDK classifies it.
package enum HostGitSDKVerbClass: String, Sendable, Equatable, CaseIterable {
    case read
    case hookFiring = "hook-firing"
    case network
}

/// Why the SDK refused a git call before spawning it. Nothing is refused by version.
package enum HostGitSDKRefusal: String, Error, Sendable, Equatable, CaseIterable {
    case pointerMismatch, gitEntryNotRegular, profileUnavailable
    case linkBelowRoot, verbRefusedInProfile, partialCloneWrite
    /// h3-sdk-fix-4-p2 (review 6 R6-1; the app's `HostGitLocationRefusal.reftable`, M15): the repository stores its refs in
    /// the reftable format, refused in this version.
    case reftable
    /// h3-sdk-fix-4-p2 (review 8 F1; the app's `HostGitRefusal.autostashPresent`, M16): an autostash git would apply
    /// by itself exists in the call's git directory.
    case autostashPresent
    /// h3-sdk-fix-4-p2 (review 7 F2): the folder an `init` wrote into was replaced, or moved, between the check and
    /// the call's end (the app's `HostGitRefusal.setupDestinationReplaced`, M31).
    case initTargetReplaced
    /// h3-sdk-fix-7 (item 2; the app's `HostGitLocationRefusal.readTimedOut`, round 6g, H3-D133 revised): a read without the
    /// profile (an inert query: `rev-parse`'s path and flag forms, `config`'s read forms, `worktree list`) did not answer
    /// within the runner's bound for such reads (`HostGitHardening.effectiveUnprofiledReadTimeout`) and was killed; one log
    /// line `hostgit.refused runner=sdk repo=<hash> verb=<v> code=read-timed-out` (no path, no value).
    case readTimedOut
    /// h3-sdk-fix-8 (S7-2; the app's Y6g-3, H3-D169): a read without the profile printed more than the runner keeps of
    /// one stream (`HostGitHardening.capturedOutputLimit`, 8 MiB) on its standard output or its standard error. Its
    /// process group was killed (SIGTERM, SIGKILL after the grace; the child collected after that), and the call failed
    /// with this instead of a cut answer a caller could take for a whole one. One log line `hostgit.refused runner=sdk repo=<hash> verb=<v> code=read-output-too-large`
    /// (no path, no value).
    /// h3-sdk-fix-9 (S8-1, S8-9): now for EVERY call the runner makes: a captured stream past its limit (the caller's own,
    /// or `HostGitHardening.defaultCapturedOutputLimit`, 64 MiB, for every call that is not a read without the profile;
    /// 8 MiB for those, whatever the caller passed), or `runRedirected`'s output file past its limit (the caller's own,
    /// or `HostGitHardening.redirectedOutputLimit`; 8 MiB for a read without the profile), the file then emptied. The log
    /// line of a call other than a read without the profile has `code=output-too-large` (`repo=-` and `verb=-` when the
    /// call had no location or was not git).
    case readOutputTooLarge
    /// h3-sdk-fix-9 (S8-2): a file git reads whole before it prints anything is larger than the package lets it read
    /// (`<C>/config` or a `config.worktree` over 1 MiB, `HEAD` or an admin folder's `gitdir`/`commondir`/`HEAD` over
    /// 8 KiB, a `locked` over 64 KiB), or `<C>/worktrees` holds more than 4096 entries; refused before anything is
    /// spawned (`HostGitHardening.checkFilesReadWhole`). The app refuses the same `config` files with its
    /// `unreadableState` (H3-D169).
    case repositoryStateTooLarge
}

/// What the autostash look found (h3-sdk-fix-5-q2; the app's `HostGitAutostash.Finding`, round 6e): an autostash git
/// would apply (`merge`, the loose `MERGE_AUTOSTASH`; `rebase-merge`; `rebase-apply`; `packed-refs`), refused with
/// `.autostashPresent`; or something the look could not read, refused with the location refusal that describes it.
enum HostGitSDKAutostashFinding: Equatable, Sendable {
    case autostash(String)
    case location(HostGitSDKRefusal, String)

    /// The refusal `prepare` returns.
    var refusal: HostGitSDKRefusal {
        switch self {
        case .autostash: return .autostashPresent
        case .location(let refusal, _): return refusal
        }
    }

    /// The log's code: the app's LOG2 `reason=autostash-<code>` and its `raced` line's `what=`.
    var code: String {
        switch self {
        case .autostash(let what): return what
        case .location(_, let what): return "unreadable-" + what
        }
    }
}

// MARK: - Helpers the SDK runner shares (internal to HydrangeaCore; part E's, not part of the frozen contract)

extension HostGitHardening {
    /// The index of the verb: the first argument that is neither a global option nor a global option's value.
    static func verbIndex(of args: [String]) -> Int? {
        var index = 0
        while index < args.count {
            let argument = args[index]
            if globalOptionsWithValue.contains(argument) {
                index += 2
                continue
            }
            if argument.hasPrefix("-") {
                index += 1
                continue
            }
            return index
        }
        return nil
    }

    /// The app's `profileKind` for a located call (review S5): true for an inert query, the inert list's forms
    /// (`HostGitSDKProfile.inertQueryVerbs`) with `rev-parse` and `config` only in their read forms; a call
    /// with no verb (`--version`) runs nothing either. `arguments` are the arguments after the verb.
    /// h3-sdk-int-3: every `remote` form is profiled (out of the inert list): a plain `remote get-url origin` printed the
    /// URL of a repository the agent's `include.path` named, credentials included; `remoteIsReadForm` still decides
    /// `verbClass`.
    /// h3-sdk-fix-7 (C-2, review sdk-3 S5-2): a `config` read that asks for `--includes` is NOT inert: it runs under the
    /// profile, whose config holds no repository include (in the plain location git would follow the repository's own
    /// `include.path`/`includeIf`, since git takes the last of `--includes`/`--no-includes`). An abbreviation (`--incl`)
    /// is an unknown option to `configIsReadForm`, so not a read form, so profiled already. Here the app differs on
    /// purpose: it profiles every `config` call (plan 4.3; H3-D152).
    static func isInertQuery(verb: String, arguments: [String]) -> Bool {
        guard !verb.isEmpty else { return true }
        guard HostGitSDKProfile.inertQueryVerbs.contains(where: { matches(form: $0, verb: verb, rest: arguments) })
        else { return false }
        switch verb {
        case "rev-parse": return revParseIsInert(arguments)
        case "config":
            return configIsReadForm(arguments, allowingOtherSources: false) && !arguments.contains("--includes")
        case "worktree": return true   // `worktree list`, matched above
        default: return false
        }
    }

    /// h3-sdk-int-4 (assigned correction two), h3-sdk-fix-7 (item 2): the bound of every read without the profile (an
    /// inert query: `rev-parse`'s path and flag forms, `config`'s read forms, `worktree list`). The runner applies it
    /// whatever the caller's `timeout` (`GitRunner.effectiveTimeout`; a caller's shorter bound stays its own), and a kill
    /// at it is `.readTimedOut`. Nothing looks at the repository's config before such a read: a FIFO its config includes
    /// holds the read at most this long, the follower's lease with it.
    package static let unprofiledReadTimeout: TimeInterval = 30

    /// h3-sdk-fix-7 (item 2): the bound `GitRunner` applies to every read without the profile (`unprofiledReadTimeout`; in
    /// DEBUG the task's `testUnprofiledReadTimeout` when set).
    static var effectiveUnprofiledReadTimeout: TimeInterval {
        #if DEBUG
        return testUnprofiledReadTimeout ?? unprofiledReadTimeout
        #else
        return unprofiledReadTimeout
        #endif
    }

    /// h3-sdk-int-4 (assigned correction two): an un-profiled read that git did not finish within its time limit is a
    /// refusal (`.readTimedOut`, one line with `code=read-timed-out`), never a
    /// `GitError.timedOut` a caller might read as "no answer". Called by the runner (`GitRunner.run`,
    /// `runRedirected`) for a located call that ran without the profile and was killed at the runner's bound for such
    /// reads (`effectiveUnprofiledReadTimeout`).
    static func unprofiledReadTimedOut(verb: String, commonDirectory: String) -> HostGitSDKRefusal {
        log(
            "hostgit.refused runner=sdk repo=\(repositoryHash(commonDirectory)) verb=\(verb) code=read-timed-out",
            notice: true)
        return .readTimedOut
    }

    /// h3-sdk-fix-8 (S7-2; the app's Y6g-3 (b), H3-D169: 8 MiB): the most bytes the runner keeps of one captured stream
    /// (standard output, standard error) of a read without the profile and of a probe child. An agent can make such a
    /// read print without end (a `.git/config` of matching lines for `config --get-regexp`, a huge
    /// `worktrees/<id>/gitdir` for `worktree list --porcelain`); the runner counts as it reads, and past this it kills
    /// the child's process group and fails the call (`.readOutputTooLarge`; a probe gives nil), never handing on a cut
    /// answer. Honest answers of these reads are a few kilobytes (`worktree list` about 200 bytes per worktree).
    package static let capturedOutputLimit = 8 << 20

    /// h3-sdk-fix-8 (S7-2): the limit `GitRunner` applies (`capturedOutputLimit`; in DEBUG the task's
    /// `testCapturedOutputLimit` when set).
    static var effectiveCapturedOutputLimit: Int {
        #if DEBUG
        return testCapturedOutputLimit ?? capturedOutputLimit
        #else
        return capturedOutputLimit
        #endif
    }

    /// h3-sdk-fix-8 (S7-2): a read without the profile that printed more than `capturedOutputLimit` on one stream is a
    /// refusal (`.readOutputTooLarge`, one line with `code=read-output-too-large`; no path, no value). Called by the
    /// runner (`GitRunner.run`, `runRedirected`) once the child's group has been killed and the child has exited (it is
    /// collected after the group's SIGKILL sweep, as at a time-out).
    static func unprofiledReadOutputTooLarge(verb: String, commonDirectory: String) -> HostGitSDKRefusal {
        log(
            "hostgit.refused runner=sdk repo=\(repositoryHash(commonDirectory)) verb=\(verb) code=read-output-too-large",
            notice: true)
        return .readOutputTooLarge
    }

    /// h3-sdk-fix-9 (S8-1): the most bytes the runner keeps of one captured stream of every call that is not a read
    /// without the profile (profiled calls, calls with no location, programs that are not git, streamed calls) when the
    /// caller passes no limit of its own (`GitRunner.run(_:in:env:timeout:outputLimit:)`). No honest package call that
    /// relies on it reaches it: the outputs that scale with a repository pass their own limit (below). An agent can
    /// inflate other outputs nearly for free (a planted commit whose message is gigabytes costs about a megabyte of
    /// disk), so a caller that reads one short answer passes a small limit (the follower's marker: 64 KiB), and a caller
    /// whose honest output has no bound redirects it to a file instead (`runRedirected`, as the restore's object walk
    /// does).
    ///
    /// Callers with a larger explicit limit (about 60 to 150 bytes a path, up to two million paths):
    /// `ls-files -z -s` in `ProjectConvergenceFollower.addAll` and `HydrangeaSnapshotter.gitlinkPaths` (256 MiB),
    /// `ls-tree -r -l -z` in `LaneReplica.blobs` (256 MiB), `ls-files` in `LaneCapturer.lsFiles` (128 MiB),
    /// `status --porcelain -uall -z` in `HydrangeaNodeConvergence.scan` (128 MiB).
    ///
    /// Worst-case memory: a call holds at most its limit per stream, twice over (the bytes and their `String` copy), for
    /// two streams; the spawn gate runs 6 calls at once (`GitRunner.maxConcurrentSpawns`): 6 × 2 × 2 × 64 MiB = 1.5 GiB
    /// at this default. A call with a larger explicit limit adds up to 2 × 256 MiB for its one large stream (those calls
    /// are rare and gated too); calls the gate does not count (an explicit bound above 120 s, streamed calls) add theirs.
    package static let defaultCapturedOutputLimit = 64 << 20

    /// h3-sdk-fix-9 (S8-9): the most bytes `runRedirected` lets a call write to its output file when the caller passes no
    /// limit of its own (`GitRunner.runRedirected(_:in:env:stdinFile:stdoutFile:timeout:outputLimit:)`): a whole pack,
    /// or a lane's blobs, is the honest largest; past it the child's group is killed, the file emptied and the call
    /// refused (`.readOutputTooLarge`). A read without the profile keeps `capturedOutputLimit` (8 MiB) here too.
    package static let redirectedOutputLimit = 16 << 30

    /// h3-sdk-fix-9 (S8-1): `defaultCapturedOutputLimit`, in DEBUG the task's `testDefaultCapturedOutputLimit` when set.
    static var effectiveDefaultCapturedOutputLimit: Int {
        #if DEBUG
        return testDefaultCapturedOutputLimit ?? defaultCapturedOutputLimit
        #else
        return defaultCapturedOutputLimit
        #endif
    }

    /// h3-sdk-fix-9 (S8-9): `redirectedOutputLimit`, in DEBUG the task's `testRedirectedOutputLimit` when set.
    static var effectiveRedirectedOutputLimit: Int {
        #if DEBUG
        return testRedirectedOutputLimit ?? redirectedOutputLimit
        #else
        return redirectedOutputLimit
        #endif
    }

    /// h3-sdk-fix-9 (S8-1): the byte limit of one captured stream of a call: the caller's own (`explicit`, a negative
    /// one read as 0) or `effectiveDefaultCapturedOutputLimit`; for a read without the profile never more than
    /// `effectiveCapturedOutputLimit` (8 MiB), whatever the caller passed. Nil (no limit) only where a DEBUG override is
    /// not positive, which round 8's seam already allowed; a release build always has a limit.
    static func capturedStreamLimit(unprofiledRead: Bool, explicit: Int?) -> Int? {
        chosenLimit(unprofiledRead: unprofiledRead, explicit: explicit, general: effectiveDefaultCapturedOutputLimit)
    }

    /// h3-sdk-fix-9 (S8-9): the byte limit of `runRedirected`'s output file: as `capturedStreamLimit(unprofiledRead:
    /// explicit:)`, with `effectiveRedirectedOutputLimit` as the default.
    static func redirectedFileLimit(unprofiledRead: Bool, explicit: Int?) -> Int? {
        chosenLimit(unprofiledRead: unprofiledRead, explicit: explicit, general: effectiveRedirectedOutputLimit)
    }

    private static func chosenLimit(unprofiledRead: Bool, explicit: Int?, general: Int) -> Int? {
        var chosen: Int? = explicit.map { max(0, $0) } ?? (general > 0 ? general : nil)
        let readCap = effectiveCapturedOutputLimit
        if unprofiledRead, readCap > 0 { chosen = min(chosen ?? readCap, readCap) }
        return chosen
    }

    /// h3-sdk-fix-9 (S8-1, S8-9): a call other than a read without the profile whose captured stream or output file
    /// passed its limit is refused the same way (`.readOutputTooLarge`), with one log line `hostgit.refused runner=sdk
    /// repo=<hash or -> verb=<v or -> code=output-too-large` (no path, no value).
    static func capturedOutputTooLarge(verb: String?, commonDirectory: String?) -> HostGitSDKRefusal {
        let repository = commonDirectory.map { repositoryHash($0) } ?? "-"
        let named = verb.flatMap { $0.isEmpty ? nil : $0 } ?? "-"
        log("hostgit.refused runner=sdk repo=\(repository) verb=\(named) code=output-too-large", notice: true)
        return .readOutputTooLarge
    }

    /// h3-sdk-fix-8 (S7-4; the app's H3-D168, its three values): the trace2 targets switched off, locked in the
    /// environment of every read without the profile (`prepare`) and of the user listing (`userListingEnvironment`).
    /// `0`, not empty: an empty value would leave a `trace2.*Target` setting of the user's files in force.
    static let trace2Disabled: [String: String] = ["GIT_TRACE2": "0", "GIT_TRACE2_EVENT": "0", "GIT_TRACE2_PERF": "0"]

    /// Row g's verbs, for the runner's refusal of the staging verbs when a repository's named file could not be copied.
    static func stagesOrChecksOut(_ args: [String]) -> Bool {
        isStagingCall(args)
    }

    /// S0-10's config-writing calls (3.12.4), the app's `HostGitArgs.isConfigWriting` as a superset: `push -u`,
    /// `branch --track|-u|-d|-D|-c|-C`, `remote add|set-url|rename|remove|set-head|set-branches`,
    /// every `worktree add`, `checkout` and `switch` without a `--` path list, and every `config` form that is not a
    /// read form (h3-sdk-fix-8, S7-10: a profiled read asking for `--includes` is not inert and still no write). They
    /// hold the builder's per-`C` gate from their before-listing to their installed replay (review S9).
    static func isConfigWriting(_ args: [String]) -> Bool {
        guard let index = verbIndex(of: args) else { return false }
        let rest = Array(args[(index + 1)...])
        let before = rest.firstIndex(of: "--").map { Array(rest[..<$0]) } ?? rest
        switch args[index] {
        case "push":
            return before.contains { $0 == "-u" || $0 == "--set-upstream" }
        case "branch":
            let flags: Set<String> = [
                "--track", "-t", "--set-upstream-to", "-u", "--unset-upstream", "-d", "-D", "--delete",
                "-c", "-C", "--copy",
            ]
            return before.contains { flags.contains($0) || $0.hasPrefix("--track=") || $0.hasPrefix("--set-upstream-to=") }
        case "remote":
            let subcommand = positionalArguments(rest).first ?? ""
            return ["add", "set-url", "rename", "remove", "rm", "set-head", "set-branches"].contains(subcommand)
        case "worktree":
            // Every `worktree add` (review SF4, the app's S3a): git's DWIM may write `branch.<b>.*` for any form.
            return rest.first == "add"
        case "checkout", "switch":
            return !rest.contains("--")
        case "config":
            // h3-sdk-fix-7 (C-2): every form that is not a read form. A read asking for `--includes` is profiled
            // (`isInertQuery`) but still no write; every other form answers as `!isInertQuery` did.
            return !configIsReadForm(rest, allowingOtherSources: false)
        default:
            return false
        }
    }

    // MARK: The `init` target (h3-sdk-fix-4-p2, review 7 F2 and F4)

    /// The record of an `init` call's target (review 7 F2): the folder must exist and resolve, and every directory on
    /// its resolved path must be a real directory, each identity kept. `.pointerMismatch` otherwise: no package caller
    /// makes `init` create its folder (materialization creates it first, in a staging folder below the control base,
    /// which agents of the shared control container can write).
    static func initTarget(args: [String], cwd: String) -> Result<HostGitSDKInitTarget, HostGitSDKRefusal> {
        guard let parsed = parsedInit(args) else { return .failure(.pointerMismatch) }
        if parsed.refused { return .failure(.verbRefusedInProfile) }
        let lexical = initTargetPath(args: args, cwd: cwd, operand: parsed.operand)
        guard let resolved = canonicalPath(lexical), let chain = identityChain(resolved) else {
            return .failure(.pointerMismatch)
        }
        let leading = args[..<(verbIndex(of: args) ?? args.count)]
        return .success(HostGitSDKInitTarget(
            lexical: lexical, resolved: resolved, bare: parsed.bare, chain: chain,
            runsInTarget: parsed.operand == nil && !leading.contains("-C")))
    }

    /// True when `target` still resolves as recorded and every directory on the way has its recorded identity; before
    /// the spawn (`beforeSpawn`) also that the folder still holds no repository: no `.git` entry, or for `--bare` no
    /// `HEAD`, `config` or `commondir`, looked up relative to a descriptor of the folder without following a link.
    static func initTargetUnchanged(_ target: HostGitSDKInitTarget, beforeSpawn: Bool) -> Bool {
        guard let resolved = canonicalPath(target.lexical), HydrangeaPathBytes.same(resolved, target.resolved),
            identityChain(target.resolved) == target.chain
        else { return false }
        guard beforeSpawn else { return true }
        let names = target.bare ? ["HEAD", "config", "commondir"] : [".git"]
        #if os(Windows)
        return names.allSatisfy { entryKind(joined(target.resolved, $0), followingLinks: false) == .missing }
        #else
        guard let directory = openTargetDirectory(target) else { return false }
        defer { _ = close(directory) }
        for name in names {
            var info = stat()
            if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT { return false }
        }
        return true
        #endif
    }

    /// After an `init` that exited 0 (review 7 F2): the target unchanged, and what git made inspected through a
    /// descriptor of the target opened without following a link (the app's two-level scan): the new `.git` a real
    /// directory with no link among its entries or among the entries of any directory directly inside it; for `--bare`,
    /// the names git writes into the target (`HEAD`, `config`, `description`, `hooks`, `info`, `objects`, `refs`) none a
    /// link, and no link directly inside those that are directories.
    static func initResultIsClean(_ target: HostGitSDKInitTarget) -> Bool {
        guard initTargetUnchanged(target, beforeSpawn: false) else { return false }
        #if os(Windows)
        return true
        #else
        guard let directory = openTargetDirectory(target) else { return false }
        defer { _ = close(directory) }
        guard target.bare else { return directoryHoldsNoLink(at: directory, ".git", depth: 2) }
        for name in ["HEAD", "config", "description", "hooks", "info", "objects", "refs"] {
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                return false
            }
            switch WrittenNames.kind(ofMode: UInt32(info.st_mode)) {
            case .regular: continue
            case .directory: guard directoryHoldsNoLink(at: directory, name, depth: 1) else { return false }
            default: return false
            }
        }
        return true
        #endif
    }

    /// `/` and each component of `path` (absolute, resolved), by `lstat`, cut at the `/` byte; nil when any of them is
    /// missing or not a real directory.
    private static func identityChain(_ path: String) -> [HostGitSDKInitTarget.Identity]? {
        var chain: [HostGitSDKInitTarget.Identity] = []
        var current = "/"
        for component in [""] + HydrangeaPathBytes.nonEmptyComponents(path) {
            if !component.isEmpty { current = joined(current, component) }
            #if os(Windows)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: current),
                attributes[.type] as? FileAttributeType == .typeDirectory
            else { return nil }
            chain.append(HostGitSDKInitTarget.Identity(
                device: 0, inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0))
            #else
            var info = stat()
            guard Foundation.lstat(current, &info) == 0,
                WrittenNames.kind(ofMode: UInt32(info.st_mode)) == .directory
            else { return nil }
            chain.append(HostGitSDKInitTarget.Identity(
                device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(truncatingIfNeeded: info.st_ino)))
            #endif
        }
        return chain
    }

    #if !os(Windows)
    /// The target opened `O_DIRECTORY | O_NOFOLLOW`, kept only when its identity is the chain's last; nil otherwise.
    private static func openTargetDirectory(_ target: HostGitSDKInitTarget) -> Int32? {
        let directory = open(target.resolved, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        var info = stat()
        guard fstat(directory, &info) == 0, let last = target.chain.last,
            last == HostGitSDKInitTarget.Identity(
                device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(truncatingIfNeeded: info.st_ino))
        else {
            _ = close(directory)
            return nil
        }
        return directory
    }

    /// h3-sdk-fix-7 (item 5): the `init` target opened `O_DIRECTORY | O_NOFOLLOW`, kept only when its identity is the checked
    /// chain's last (`openTargetDirectory`); the caller owns and closes the descriptor. Nil otherwise.
    static func openedInitTarget(_ target: HostGitSDKInitTarget) -> Int32? { openTargetDirectory(target) }

    /// `name` inside the directory open at `parent` is a real directory (opened without following a link) none of
    /// whose entries is a link or of another kind than a regular file or a directory; with `depth` above 1 the same for
    /// each directory among them. At most `WrittenNames.maxEntries` entries in each; a name that is not UTF-8 fails.
    private static func directoryHoldsNoLink(at parent: Int32, _ name: String, depth: Int) -> Bool {
        let opened = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard opened >= 0 else { return false }
        guard let stream = fdopendir(opened) else {
            _ = close(opened)
            return false
        }
        defer { _ = closedir(stream) }
        var directories: [String] = []
        var count = 0
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                if errno != 0 { return false }
                break
            }
            let entryName: [CChar] = withUnsafePointer(to: &item.pointee.d_name) { tuple in
                let raw = UnsafeRawPointer(tuple).assumingMemoryBound(to: CChar.self)
                return Array(UnsafeBufferPointer(start: raw, count: strlen(raw) + 1))
            }
            if entryName == [0x2E, 0] || entryName == [0x2E, 0x2E, 0] { continue }
            count += 1
            guard count <= WrittenNames.maxEntries else { return false }
            var info = stat()
            guard fstatat(dirfd(stream), entryName, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
            switch WrittenNames.kind(ofMode: UInt32(info.st_mode)) {
            case .regular:
                continue
            case .directory:
                guard let decoded = HydrangeaPathBytes.string(entryName.dropLast().map { UInt8(bitPattern: $0) })
                else { return false }
                directories.append(decoded)
            default:
                return false
            }
        }
        guard depth > 1 else { return true }
        for child in directories where !directoryHoldsNoLink(at: dirfd(stream), child, depth: depth - 1) {
            return false
        }
        return true
    }
    #endif

    #if DEBUG
    /// Tests only (review SF6): run by a profiled call's after-steps after its child exited and before the replay reads
    /// `S/config`, so a test orders another call into exactly that window. Task-local, never process-wide.
    @TaskLocal static var testBeforeReplay: (@Sendable () async -> Void)?
    #endif

    /// Step 5b and the alternates rule (reviews MF3 and MF4; the app's private `ResolverNames`, ported) for one located
    /// call, before it is spawned: the record the after-call comparison (`writtenNamesChanged`) takes, or the refusal
    /// (`linkBelowRoot`, as the app's). Applied to every repository the SDK runner is given, except the names (not the
    /// alternates) of one whose common directory lies inside `packageRoot`, the package's own storage root (the profile
    /// root): `C` passed the structural rule (`realpath(C) == C`) and the root is canonical, owner-checked and 0700, so a
    /// common directory lexically inside it is really there; one that only names that place through a link fails
    /// `realpath(C) == C` before this runs.
    static func writtenNames(
        gitDirectory: String, commonDirectory: String, packageRoot: String?
    ) -> Result<HostGitSDKWrittenNames, HostGitSDKRefusal> {
        writtenNames(gitDirectory: gitDirectory, commonDirectory: commonDirectory, packageRoot: packageRoot, forCall: [])
    }

    /// `writtenNames` told the call it is the record for (h3-sdk-fix-3, the app's round 5b): `arguments` is the call's
    /// whole argument list after `git`. For a verb that updates refs other than the current branch's
    /// (`updatesOtherRefs`, the app's `ResolverCall.updatesOtherRefs`), every entry below `<C>/refs` and `<C>/logs/refs`
    /// (and `<T>/refs`, `<T>/logs/refs` for a linked worktree) must be a real directory or a regular file, walked through
    /// descriptors that follow no link, at most 50,000 entries and 32 levels; the record then carries
    /// `WrittenNames.walkedKey` and the after-call comparison walks again. Nothing is handed over through thread or
    /// task state: the runner passes its own call. Not for a repository inside the package's root (names exempt).
    static func writtenNames(
        gitDirectory: String, commonDirectory: String, packageRoot: String?, forCall arguments: [String]
    ) -> Result<HostGitSDKWrittenNames, HostGitSDKRefusal> {
        let exempt = packageRoot.map { HydrangeaPathBytes.isStrictlyInside(commonDirectory, $0) } ?? false
        // h3-sdk-fix-6-r2 (review sdk-3 F-2, the app's RB-1): the ref an `update-ref` names is looked at as `HEAD`'s
        // target is (`updateRefNames`): no link on its path or its reflog's, and its loose file no symbolic ref.
        var namedRefs: [[String]] = []
        if !exempt {
            switch updateRefNames(arguments, linkedWorktree: !WrittenNames.sameBytes(gitDirectory, commonDirectory)) {
            case .failure(let refusal): return .failure(refusal)
            case .success(let names): namedRefs = names
            }
        }
        var keys: [String: HostGitSDKWrittenNames.Identity]
        switch WrittenNames.inspect(
            gitDirectory: gitDirectory, commonDirectory: commonDirectory, names: !exempt, alsoTarget: nil,
            alsoRefs: namedRefs)
        {
        case .failure(let refusal): return .failure(refusal)
        case .success(let found): keys = found
        }
        if !exempt, !arguments.isEmpty, updatesOtherRefs(arguments) {
            guard WrittenNames.refsHoldNoLink(gitDirectory: gitDirectory, commonDirectory: commonDirectory) else {
                return .failure(.linkBelowRoot)
            }
            keys[WrittenNames.walkedKey] = WrittenNames.kindOnly
        }
        return .success(HostGitSDKWrittenNames(
            gitDirectory: gitDirectory, commonDirectory: commonDirectory, names: !exempt, keys: keys))
    }

    /// h3-sdk-fix-6-r2 (review sdk-3 F-2): the refs an `update-ref` call writes, as components below `C`, for step 5b to
    /// look at as it looks at `HEAD`'s target. Empty for any other verb, for `--stdin` (the names are in the input;
    /// `prepare` inserts `--no-deref` for it instead, see `verbFlags`) and for `HEAD` (a `--no-deref` update writes
    /// `G/HEAD`, a regular file by (b); a dereferencing one writes the target `inspect` already checks). Refused
    /// (`.linkBelowRoot`): any other name that is not a well-formed `refs/…` name (a pseudo-ref git keeps directly in `G`,
    /// such as `ORIG_HEAD` or `MERGE_AUTOSTASH`, included: the package writes none, and the lock fence's ref comes from a
    /// peer's manifest), a per-worktree name (`refs/bisect/`, `refs/worktree/`, `refs/rewritten/`) in a linked worktree
    /// (git writes it below `G`, which this look does not cover; the package writes none), and an option this parser
    /// does not know (git's options of `update-ref`: `-m <reason>`, `-d`, `--no-deref`, `--create-reflog`, `-z`,
    /// `--stdin`, `--batch-updates`).
    static func updateRefNames(_ arguments: [String], linkedWorktree: Bool) -> Result<[[String]], HostGitSDKRefusal> {
        guard let index = verbIndex(of: arguments), arguments[index] == "update-ref" else { return .success([]) }
        let rest = arguments[(index + 1)...]
        let flags: Set<String> = ["-d", "--no-deref", "--create-reflog", "-z", "--batch-updates"]
        var name: String?
        var stdin = false
        var optionsEnded = false
        var position = rest.startIndex
        while position < rest.endIndex {
            let argument = rest[position]
            position += 1
            if !optionsEnded {
                if argument == "--" || argument == "--end-of-options" {
                    optionsEnded = true
                    continue
                }
                if argument == "-m" {
                    position += 1
                    continue
                }
                if argument == "--stdin" {
                    stdin = true
                    continue
                }
                if argument.hasPrefix("-"), argument != "-" {
                    guard flags.contains(argument) || (argument.hasPrefix("-m") && argument.count > 2) else {
                        return .failure(.linkBelowRoot)
                    }
                    continue
                }
            }
            if name == nil { name = argument }
        }
        guard !stdin, let name, name != "HEAD" else { return .success([]) }
        let bytes = Array(name.utf8)
        guard bytes.starts(with: Array("refs/".utf8)), bytes.count > 5, WrittenNames.refnameIsWellFormed(bytes[...]) else {
            return .failure(.linkBelowRoot)
        }
        if linkedWorktree,
            ["refs/bisect/", "refs/worktree/", "refs/rewritten/"].contains(where: { bytes.starts(with: Array($0.utf8)) })
        {
            return .failure(.linkBelowRoot)
        }
        return .success([HydrangeaPathBytes.components(name)])
    }

    /// The app's `ResolverNames.changed`: true when the names no longer pass (the ref recorded at the check checked as
    /// well as the one `HEAD` names now), a fixed directory present at the check is gone, or the alternates file
    /// appeared, disappeared or is another file. Kinds only: an honest rewrite or a file that appeared is no change.
    static func writtenNamesChanged(_ record: HostGitSDKWrittenNames) -> Bool {
        let target = record.keys.keys.first { $0.hasPrefix(WrittenNames.targetKeyPrefix) }
            .map { String($0.dropFirst(WrittenNames.targetKeyPrefix.count)) }
        // h3-sdk-fix-6-r2: the refs an `update-ref` named, looked at again (after the call each is a plain ref or absent).
        let namedRefs = record.keys.keys.filter { $0.hasPrefix(WrittenNames.namedRefKeyPrefix) }.sorted()
            .map { HydrangeaPathBytes.components(String($0.dropFirst(WrittenNames.namedRefKeyPrefix.count))) }
        guard case .success(let now) = WrittenNames.inspect(
            gitDirectory: record.gitDirectory, commonDirectory: record.commonDirectory, names: record.names,
            alsoTarget: target, alsoRefs: namedRefs)
        else { return true }
        for key in WrittenNames.fixedDirectoryKeys(gitDirectory: record.gitDirectory, commonDirectory: record.commonDirectory)
        where record.keys[key] != nil && now[key] == nil {
            return true
        }
        if record.keys[WrittenNames.alternatesKey] != now[WrittenNames.alternatesKey] { return true }
        // The walk of every ref and reflog again when the record made it (a verb that updates other refs, round 5b).
        if record.keys[WrittenNames.walkedKey] != nil,
            !WrittenNames.refsHoldNoLink(gitDirectory: record.gitDirectory, commonDirectory: record.commonDirectory)
        {
            return true
        }
        return false
    }

    /// The first `x.y` or `x.y.z` in `text` ("git version 2.39.5 (Apple Git-154)", "2.47.1.windows.1", "2.56.0").
    static func parsedVersion(_ text: String?) -> (major: Int, minor: Int, patch: Int)? {
        guard let text else { return nil }
        for token in text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" || $0 == "(" }) {
            let parts = token.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count >= 2, let major = Int(parts[0]), let minor = Int(parts[1]) else { continue }
            let patch = parts.count >= 3 ? Int(parts[2]) ?? 0 : 0
            return (major, minor, patch)
        }
        return nil
    }

    /// Lexical: an absolute path with no `.`, `..` or empty components; never touches the file system. Cut at the `/`
    /// BYTE and compared as bytes (h3-sdk-fix-4-p2, review 10 S2-2: a `Character` cut kept `a/\u{301}b/..` as one name
    /// and popped two kernel components); a `..` at the top stays at `/`, as before.
    static func standardized(_ path: String) -> String {
        var components: [ArraySlice<UInt8>] = []
        let bytes = Array(path.utf8)
        for component in bytes.split(separator: HydrangeaPathBytes.slash, omittingEmptySubsequences: true) {
            if component.elementsEqual([0x2E]) { continue }
            if component.elementsEqual([0x2E, 0x2E]) {
                if !components.isEmpty { components.removeLast() }
                continue
            }
            components.append(component)
        }
        var result: [UInt8] = []
        for component in components {
            result.append(HydrangeaPathBytes.slash)
            result.append(contentsOf: component)
        }
        return result.isEmpty ? "/" : String(decoding: result, as: UTF8.self)
    }

    /// `realpath(3)`; nil when it fails, or when the resolved path is not UTF-8 (a link's target read from disk on
    /// Linux: decoding it would give U+FFFD, a name that does not exist).
    static func canonicalPath(_ path: String) -> String? {
        #if os(Windows)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        #else
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        let bytes = UnsafeRawBufferPointer(start: UnsafeRawPointer(resolved), count: Int(strlen(resolved)))
        return HydrangeaPathBytes.string(Array(bytes))
        #endif
    }

    /// The first 8 hex digits of SHA-256 of the string's UTF-8 bytes (section 3.13, H3-D118): the only repository
    /// identifier in a line.
    static func repositoryHash(_ commonDirectory: String) -> String {
        let digest = SHA256.hash(data: Data(commonDirectory.utf8))
        return digest.prefix(4).map { byte in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()
    }

    /// Writes one host-git line (section 3.13, category `hostgit`) at info, or notice when `notice`. Never paths, never
    /// values.
    static func log(_ line: String, notice: Bool = false) {
        #if DEBUG
        // h3-sdk-fix-5-q2: tests read the lines of their own task (the `raced` line, the gate's refusal line).
        testLogSink?(line)
        #endif
        if notice {
            hostGitLog.notice("\(line, privacy: .public)")
        } else {
            hostGitLog.info("\(line, privacy: .public)")
        }
    }
}

// MARK: - Step 5b and the alternates rule (h3-sdk-fix-2, reviews MF3 and MF4; internal to HydrangeaCore)

/// What `HostGitHardening.writtenNames` recorded before a call, for the comparison after it. Keys are relative to `C`
/// (as the app's `commonChildren`); values are a kind-only marker or the alternates file's identity.
struct HostGitSDKWrittenNames: Sendable, Equatable {
    struct Identity: Sendable, Equatable {
        let device: UInt64
        let inode: UInt64
    }

    let gitDirectory: String
    let commonDirectory: String
    /// False for a repository inside the package's own root: only the alternates rule applies there.
    let names: Bool
    let keys: [String: Identity]
}

/// What the runner records of an `init` call's target before the spawn and compares immediately before it and after
/// the call (h3-sdk-fix-4-p2, review 7 F2; the app's identity kept for `init` and `clone`): the folder `init` writes
/// into, as named and as resolved, and the identity of `/` and of every directory on the resolved path.
struct HostGitSDKInitTarget: Sendable, Equatable {
    struct Identity: Sendable, Equatable {
        let device: UInt64
        let inode: UInt64
    }

    /// The folder as `init` names it (lexical) and as it resolved at the check (`realpath`).
    let lexical: String
    let resolved: String
    let bare: Bool
    /// `/`, then each component of `resolved`, by `lstat`; none a link.
    let chain: [Identity]
    /// No operand and no `-C`: the runner starts git in `resolved` itself, so the spawn's own change of directory never
    /// follows a link swapped into the named path after the last check (only a swap on the resolved path itself, the
    /// known race, remains).
    let runsInTarget: Bool
}

/// The app's `ResolverNames` (`Sources/NucleicCore/Git/HostGitLocationResolver.swift`), ported: the same names, the same
/// three directory reads (G, C when it is not G, `<C>/objects`), the same kinds, bound and alternates rule.
enum WrittenNames {
    /// The entries read from one directory at most; more refuses.
    static let maxEntries = 1024
    /// The entries of `<C>/objects/pack` at most (the app's `maxPackEntries`, b-fix-4 D6).
    static let maxPackEntries = 10_000
    /// In `<C>/objects/info`: each absent or a regular file; `commit-graphs` absent or a real directory (b-fix-4 D6).
    static let objectInfoFiles = ["packs", "commit-graph", "alternates", "http-alternates", "grafts"]
    /// The record's key that says the walk of every ref and reflog was made (the app's `ResolverRefs.walkedKey`).
    static let walkedKey = "5b:refs-walked"
    /// Entries visited, over all the walks of one check, and directory levels below `refs` (the app's bounds).
    static let maxRefEntries = 50_000
    static let maxRefDepth = 32
    /// In `G`: each absent or a regular file (git opens them by name, or locks them, for writing).
    /// h3-sdk-fix-4-p2 (review 8 F1): `MERGE_AUTOSTASH` added; the runner also refuses the verbs that apply it while it
    /// exists (`HostGitHardening.autostashFinding`, which also reads `<C>/packed-refs` since h3-sdk-fix-5-q2).
    static let gitDirectoryFiles = [
        "index", "HEAD", "COMMIT_EDITMSG", "MERGE_MSG", "MERGE_MODE", "SQUASH_MSG", "MERGE_HEAD", "FETCH_HEAD", "ORIG_HEAD",
        "AUTO_MERGE", "CHERRY_PICK_HEAD", "REVERT_HEAD", "REBASE_HEAD", "MERGE_AUTOSTASH",
    ]
    /// In `G`: each absent or a real directory (h3-sdk-fix-4-p2: a rebase's state folders, which hold `autostash`; git
    /// follows a link there).
    static let gitDirectoryFolders = ["rebase-merge", "rebase-apply"]
    /// In `C`: each absent or a regular file.
    static let commonDirectoryFiles = ["packed-refs", "shallow", "gc.log"]
    static let targetKeyPrefix = "HEAD:"
    /// h3-sdk-fix-6-r2: the record's key of a ref an `update-ref` names (`HostGitHardening.updateRefNames`).
    static let namedRefKeyPrefix = "update-ref:"
    static let alternatesKey = "objects/info/alternates"
    static let kindOnly = HostGitSDKWrittenNames.Identity(device: 0, inode: 0)
    /// The one name directly inside G or C that may be a link (a shared `hooks` folder; `core.hooksPath` is pinned).
    static let linkAllowed: Set<String> = ["hooks"]
    /// The alternates file's read bound (the app's `pointerReadLimit`).
    static let alternatesLimit = 4096

    enum Kind: Equatable { case directory, regular, link, other, missing }

    /// One directory's entries by folded name (the app's b-fix-4 D1), and whether any is a link.
    struct Listing {
        var kinds: [String: Kind] = [:]
        var hasLink = false

        /// The kind of the entry the volume would find for `name`, whatever letter case it is stored in.
        func kind(_ name: String) -> Kind? { kinds[WrittenNames.folded(name)] }
    }

    enum HeadTarget: Equatable {
        /// Detached (an object id), or content git itself would not take as a ref: no ref to check.
        case noRef
        /// A local branch, `refs/heads/<…>`, as components.
        case ref([String])
        /// `ref:` followed by anything but a well-formed local branch name.
        case invalid
    }

    enum Alternates {
        case absent
        case noEntry(HostGitSDKWrittenNames.Identity)
        case refused
    }

    /// The fold of a listed name: lower case. Only ASCII names reach it (a listing refuses any other), so canonical
    /// composition, which the app's fold applies first, changes nothing.
    static func folded(_ name: String) -> String { name.lowercased() }

    /// The same bytes (the app's `sameBytes`): Swift's `==` takes the two Unicode normal forms of a path as equal.
    static func sameBytes(_ left: String, _ right: String) -> Bool { Array(left.utf8) == Array(right.utf8) }

    /// The app's `inspect` (b-fix-4 D1, D2, D3, D4, D6); `names` false applies only the alternates rule (a repository
    /// inside the package's root). h3-sdk-fix-6-r2 (review sdk-3 F-2): `alsoRefs`, the refs an `update-ref` names (as
    /// components below `C`), get the checks `HEAD`'s target gets: every directory of `<C>/<ref>` and `<C>/logs/<ref>` a
    /// real directory, the last name a regular file or absent, and the loose file no symbolic ref; each is recorded under
    /// `namedRefKeyPrefix` so the after-call comparison looks again.
    static func inspect(
        gitDirectory git: String, commonDirectory common: String, names: Bool, alsoTarget: String?,
        alsoRefs: [[String]] = []
    ) -> Result<[String: HostGitSDKWrittenNames.Identity], HostGitSDKRefusal> {
        var keys: [String: HostGitSDKWrittenNames.Identity] = [:]
        guard names else {
            switch alternates(common) {
            case .absent: return .success(keys)
            case .noEntry(let identity):
                keys[alternatesKey] = identity
                return .success(keys)
            case .refused: return .failure(.linkBelowRoot)
            }
        }
        // (a) No entry directly inside G or C is a link, but `hooks`: one directory read of each, keyed by folded name;
        // two entries that fold alike or a name outside ASCII refuse (D1).
        guard let gitEntries = listing(git, allowingLinks: linkAllowed), !gitEntries.hasLink else {
            return .failure(.linkBelowRoot)
        }
        let commonEntries: Listing
        if sameBytes(git, common) {
            commonEntries = gitEntries
        } else {
            guard let entries = listing(common, allowingLinks: linkAllowed), !entries.hasLink else {
                return .failure(.linkBelowRoot)
            }
            commonEntries = entries
        }
        // (b) The files git writes by name: absent or regular files.
        for name in gitDirectoryFiles where !absentOr(gitEntries.kind(name), .regular) { return .failure(.linkBelowRoot) }
        for name in gitDirectoryFolders where !absentOr(gitEntries.kind(name), .directory) {
            return .failure(.linkBelowRoot)
        }
        for name in commonDirectoryFiles where !absentOr(commonEntries.kind(name), .regular) {
            return .failure(.linkBelowRoot)
        }
        // (c) `<G>/logs` and `<C>/logs` real directories or absent, `<G>/logs/HEAD` a regular file or absent.
        guard absentOr(gitEntries.kind("logs"), .directory), absentOr(commonEntries.kind("logs"), .directory) else {
            return .failure(.linkBelowRoot)
        }
        if gitEntries.kind("logs") == .directory {
            let logHead = kind(at: join(join(git, "logs"), "HEAD"))
            guard logHead == .regular || logHead == .missing else { return .failure(.linkBelowRoot) }
            if !sameBytes(git, common), let admin = adminKey(git) { keys[admin + "/logs"] = kindOnly }
        }
        // The ref `HEAD` names, read by its path through the bounded no-follow read whatever the listing calls it (D1):
        // missing or unreadable refuses (git finds no repository without it either).
        var targets: [[String]] = []
        guard let head = readPointer(join(git, "HEAD")) else { return .failure(.linkBelowRoot) }
        // h3-sdk-fix-4-p2 (review 6 R6-1, the app's decision for this landing, M15): a reftable repository is refused.
        // git takes each line of `reftable/tables.list` as a path below `reftable/` with no check (`../../<other
        // repository>/.git/reftable/<table>.ref`), and the next ref update locks and DELETES that outside table. The
        // stub `HEAD` git writes for reftable, or a `reftable` entry in G or C (a files-style `HEAD` beside a planted
        // stack and `extensions.refStorage = reftable`, which the builder refuses too), refuses the call. This replaces
        // round 6c-1's acceptance of the reftable shape.
        if sameBytes(head, reftableHeadStub) || gitEntries.kind("reftable") != nil || commonEntries.kind("reftable") != nil {
            return .failure(.reftable)
        }
        switch headTarget(head) {
        case .noRef: break
        case .invalid: return .failure(.linkBelowRoot)
        case .ref(let parts):
            targets.append(parts)
            keys[targetKeyPrefix + parts.joined(separator: "/")] = kindOnly
        }
        if let alsoTarget, case .ref(let parts) = headTarget("ref: " + alsoTarget), !targets.contains(parts) {
            targets.append(parts)
        }
        // Every directory component of `<C>/<ref>` and `<C>/logs/<ref>` a real directory, the final name a regular file
        // or absent; below an absent component nothing is looked at (git creates it).
        var seen: [String: Kind] = [:]
        func entry(_ parts: ArraySlice<String>) -> Kind {
            let relative = parts.joined(separator: "/")
            if let known = seen[relative] { return known }
            let found = kind(at: join(common, relative))
            seen[relative] = found
            return found
        }
        func chainHolds(_ parts: [String]) -> Bool {
            guard parts.count >= 2, let top = commonEntries.kind(parts[0]) else { return true }
            guard top == .directory else { return false }
            for end in 2..<parts.count {
                switch entry(parts[..<end]) {
                case .directory: continue
                case .missing: return true
                default: return false
                }
            }
            let last = entry(parts[...])
            return last == .regular || last == .missing
        }
        for parts in alsoRefs where !parts.isEmpty {
            if !targets.contains(parts) { targets.append(parts) }
            keys[namedRefKeyPrefix + parts.joined(separator: "/")] = kindOnly
        }
        for parts in targets where !(chainHolds(parts) && chainHolds(["logs"] + parts)) {
            return .failure(.linkBelowRoot)
        }
        // D2: the branch's own loose ref file is no symbolic ref (git follows `ref: <other>` in it and updates the other
        // ref and its reflog). A missing file (packed or unborn) is fine. Since h3-sdk-fix-6-r2 also an `update-ref`'s
        // named ref (`alsoRefs`).
        for parts in targets where entry(parts[...]) == .regular {
            guard let content = readPointer(join(common, parts.joined(separator: "/"))),
                !content.utf8.starts(with: "ref:".utf8)
            else { return .failure(.linkBelowRoot) }
        }
        guard chainHolds(["refs", "stash"]), chainHolds(["logs", "refs", "stash"]) else { return .failure(.linkBelowRoot) }
        for parts in [["refs", "heads"], ["logs", "refs"], ["logs", "refs", "heads"]] {
            guard commonEntries.kind(parts[0]) == .directory else { continue }
            switch entry(parts[...]) {
            case .directory: keys[parts.joined(separator: "/")] = kindOnly
            case .missing: continue
            default: return .failure(.linkBelowRoot)
            }
        }
        // (d) No direct child of `<C>/objects` is a link; `pack` and `info` real directories or absent. D6: no direct
        // child of `objects/pack` (up to `maxPackEntries`) or of `objects/info` is a link either, and the names git
        // writes in `objects/info` have their kinds; the alternates file absent or holding no entry.
        if commonEntries.kind("objects") == .directory {
            let objectsPath = join(common, "objects")
            guard let objects = listing(objectsPath), !objects.hasLink,
                absentOr(objects.kind("pack"), .directory), absentOr(objects.kind("info"), .directory)
            else { return .failure(.linkBelowRoot) }
            if objects.kind("pack") == .directory {
                keys["objects/pack"] = kindOnly
                guard let pack = listing(join(objectsPath, "pack"), limit: maxPackEntries), !pack.hasLink else {
                    return .failure(.linkBelowRoot)
                }
            }
            if objects.kind("info") == .directory {
                keys["objects/info"] = kindOnly
                guard let info = listing(join(objectsPath, "info")), !info.hasLink,
                    absentOr(info.kind("commit-graphs"), .directory),
                    objectInfoFiles.allSatisfy({ absentOr(info.kind($0), .regular) })
                else { return .failure(.linkBelowRoot) }
                switch alternates(common) {
                case .absent: break
                case .noEntry(let identity): keys[alternatesKey] = identity
                case .refused: return .failure(.linkBelowRoot)
                }
            }
        }
        return .success(keys)
    }

    static func fixedDirectoryKeys(gitDirectory: String, commonDirectory: String) -> [String] {
        var keys = ["objects/pack", "objects/info", "refs/heads", "logs/refs", "logs/refs/heads"]
        if !sameBytes(gitDirectory, commonDirectory), let admin = adminKey(gitDirectory) { keys.append(admin + "/logs") }
        return keys
    }

    /// `worktrees/<name>` for a linked worktree's `T`.
    static func adminKey(_ gitDirectory: String) -> String? {
        // The last `/` BYTE (review 10: corelibs `NSString.lastPathComponent` cuts at clusters on Linux).
        let name = HydrangeaPathBytes.lastComponent(gitDirectory)
        return name.isEmpty ? nil : "worktrees/" + name
    }

    static func absentOr(_ kind: Kind?, _ wanted: Kind) -> Bool { kind == nil || kind == wanted }

    /// `HEAD`'s content as git reads it (the app's `headTarget`, b-fix-4 D3 and D4), by bytes: `ref:`, then git's
    /// `isspace` skipped and trimmed (space, `\t`, `\n`, `\r` only: a `\v` or `\f` stays in the name). The ref must be a
    /// local branch, `refs/heads/<…>`, and well formed (`refnameIsWellFormed`).
    static func headTarget(_ content: String) -> HeadTarget {
        let bytes = Array(content.utf8)
        let prefix = Array("ref:".utf8)
        guard bytes.starts(with: prefix) else { return .noRef }
        let gitSpace: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]
        var target = bytes[prefix.count...]
        while let first = target.first, gitSpace.contains(first) { target = target.dropFirst() }
        while let last = target.last, gitSpace.contains(last) { target = target.dropLast() }
        let branchPrefix = Array("refs/heads/".utf8)
        guard target.starts(with: branchPrefix), target.count > branchPrefix.count, refnameIsWellFormed(target),
            let name = String(bytes: target, encoding: .utf8)
        else { return .invalid }
        // Cut at the `/` BYTE (h3-sdk-fix-4-p2, review 10): git allows bytes from 0x80 on in a ref, so a component
        // may start with a combining mark (`refs/heads/a/\u{301}b`), which a `Character` cut merges with the slash.
        // The chain check would then skip `refs/heads/a`, and a link there would take git's write outside.
        return .ref(HydrangeaPathBytes.components(name))
    }

    /// git's `check_refname_format` with no flags, as the app ports it: not `@` alone; no empty component; no component
    /// that starts with `.` or ends with `.lock`; no `..` and no `@{`; no byte below 0x20, 0x7F, space, `:`, `?`, `[`,
    /// `\`, `^`, `~` or `*`; not ending with `.`. Bytes from 0x80 on are allowed, as git allows them.
    static func refnameIsWellFormed(_ name: ArraySlice<UInt8>) -> Bool {
        guard !name.isEmpty, !name.elementsEqual("@".utf8) else { return false }
        let forbidden: Set<UInt8> = [0x20, 0x3A, 0x3F, 0x5B, 0x5C, 0x5E, 0x7E, 0x2A, 0x7F]
        var previous: UInt8 = 0
        for byte in name {
            if byte < 0x20 || forbidden.contains(byte) { return false }
            if byte == 0x2E, previous == 0x2E { return false }
            if byte == 0x7B, previous == 0x40 { return false }
            previous = byte
        }
        if name.last == 0x2E { return false }
        for component in name.split(separator: 0x2F, omittingEmptySubsequences: false) {
            if component.isEmpty || component.first == 0x2E { return false }
            if component.count >= 5, component.suffix(5).elementsEqual(".lock".utf8) { return false }
        }
        return true
    }

    /// The stub git writes in a reftable repository's `HEAD` (the app's round 6c-1, E20; measured there on 2.47.3). Since
    /// h3-sdk-fix-4-p2 it only identifies a reftable repository, which `inspect` refuses (`.reftable`); round 6c-1's
    /// shape check (`holdsReftable`) is gone with the acceptance it served.
    static let reftableHeadStub = "ref: refs/heads/.invalid"

    /// A pointer-like file (`HEAD`, a loose ref) as the app's `readPointer` reads it: the bounded no-follow,
    /// non-blocking read of a regular file (4096 bytes), trailing `\n` and `\r` bytes dropped; nil when it is missing,
    /// not a regular file, larger, not UTF-8 or holds a NUL.
    static func readPointer(_ path: String) -> String? {
        guard var bytes = HostGitHardening.readSmallRegularFile(path) else { return nil }
        while let last = bytes.last, last == 0x0A || last == 0x0D { bytes.removeLast() }
        guard !bytes.contains(0) else { return nil }
        return String(bytes: bytes, encoding: .utf8)
    }

    /// `<C>/objects/info/alternates`, opened without following a link and without blocking, at most 4096 bytes; the
    /// identity recorded is the `fstat` of that descriptor. git's own notion of an entry (`holdsNoEntry`).
    static func alternates(_ common: String) -> Alternates {
        let path = join(common, alternatesKey)
        #if os(Windows)
        guard kind(at: path) != .missing else { return .absent }
        guard kind(at: path) == .regular, let data = FileManager.default.contents(atPath: path),
            data.count <= alternatesLimit, holdsNoEntry(data)
        else { return .refused }
        return .noEntry(kindOnly)
        #else
        var descriptor: Int32
        repeat {
            descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else { return errno == ENOENT ? .absent : .refused }
        defer { _ = close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, UInt32(info.st_mode) & UInt32(S_IFMT) == UInt32(S_IFREG),
            info.st_size >= 0, Int(info.st_size) <= alternatesLimit
        else { return .refused }
        var bytes: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: alternatesLimit + 1)
        while bytes.count <= alternatesLimit {
            let wanted = alternatesLimit + 1 - bytes.count
            let count = chunk.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, wanted) }
            if count < 0 {
                if errno == EINTR { continue }
                return .refused
            }
            if count == 0 { break }
            bytes.append(contentsOf: chunk[0..<count])
        }
        guard bytes.count <= alternatesLimit, holdsNoEntry(Data(bytes)) else { return .refused }
        return .noEntry(HostGitSDKWrittenNames.Identity(
            device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(truncatingIfNeeded: info.st_ino)))
        #endif
    }

    /// git's parsing (`read_info_alternates`, `parse_alt_odb_entry`): cut at `\n`; a part that starts with `#` is a
    /// comment, an empty part is skipped, any other part (white space and a lone `\r` included) is an entry.
    static func holdsNoEntry(_ data: Data) -> Bool {
        data.split(separator: 0x0A, omittingEmptySubsequences: true).allSatisfy { $0.first == 0x23 }
    }

    /// One read of the directory at `path` (`O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK`), each entry's kind from `d_type`,
    /// `fstatat` without following only where none is given. Nil when it cannot be read or holds more than `limit`
    /// entries. A link named exactly in `allowingLinks` does not set `hasLink`. The app's b-fix-4 D1: entries are keyed
    /// by folded name, and the listing is nil when two entries fold alike or a name holds a byte outside ASCII (git
    /// writes no such name in these directories; on a volume that ignores letter case the fold finds the entry git opens).
    static func listing(_ path: String, allowingLinks: Set<String> = [], limit: Int = maxEntries) -> Listing? {
        var result = Listing()
        func add(_ name: String, _ found: Kind) -> Bool {
            guard name.utf8.allSatisfy({ $0 < 0x80 }) else { return false }
            let key = folded(name)
            guard result.kinds[key] == nil else { return false }
            if found == .link, !allowingLinks.contains(name) { result.hasLink = true }
            result.kinds[key] = found
            return true
        }
        #if os(Windows)
        guard kind(at: path) == .directory,
            let names = try? FileManager.default.contentsOfDirectory(atPath: path), names.count <= limit
        else { return nil }
        for name in names {
            let found = kind(at: join(path, name))
            if found != .missing, !add(name, found) { return nil }
        }
        return result
        #else
        var descriptor: Int32
        repeat {
            descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else { return nil }
        guard let stream = fdopendir(descriptor) else {
            _ = close(descriptor)
            return nil
        }
        defer { _ = closedir(stream) }
        var count = 0
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                if errno != 0 { return nil }
                break
            }
            let type = item.pointee.d_type
            let (name, found): (String, Kind) = withUnsafePointer(to: &item.pointee.d_name) { tuple in
                let raw = UnsafeRawPointer(tuple).assumingMemoryBound(to: CChar.self)
                let decoded = String(cString: raw)
                switch type {
                case 4: return (decoded, .directory)   // DT_DIR
                case 8: return (decoded, .regular)     // DT_REG
                case 10: return (decoded, .link)       // DT_LNK
                case 0:                                // DT_UNKNOWN: ask, without following
                    var info = stat()
                    guard fstatat(dirfd(stream), raw, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                        return (decoded, errno == ENOENT ? .missing : .other)
                    }
                    return (decoded, kind(ofMode: UInt32(info.st_mode)))
                default: return (decoded, .other)
                }
            }
            if name == "." || name == ".." || found == .missing { continue }
            count += 1
            guard count <= limit, add(name, found) else { return nil }
        }
        return result
        #endif
    }

    /// The app's `ResolverRefs.holdNoLink` (b-fix-4 D5): every entry below `<C>/refs` and `<C>/logs/refs` (and, for a
    /// linked worktree, `<T>/refs` and `<T>/logs/refs`) a real directory or a regular file, walked through descriptors
    /// opened without following a link; at most `maxRefEntries` entries over all the walks and `maxRefDepth` levels. An
    /// absent start is fine.
    static func refsHoldNoLink(gitDirectory: String, commonDirectory: String) -> Bool {
        var budget = maxRefEntries
        var starts: [(base: String, components: [String])] = [(commonDirectory, ["refs"]), (commonDirectory, ["logs", "refs"])]
        if !sameBytes(gitDirectory, commonDirectory) {
            starts += [(gitDirectory, ["refs"]), (gitDirectory, ["logs", "refs"])]
        }
        for start in starts where !walkRefs(start.base, start.components, &budget) { return false }
        return true
    }

    #if os(Windows)
    private static func walkRefs(_ base: String, _ components: [String], _ budget: inout Int) -> Bool {
        var path = base
        for component in components {
            path = join(path, component)
            switch kind(at: path) {
            case .missing: return true
            case .directory: continue
            default: return false
            }
        }
        return walkRefDirectory(path, depth: 1, &budget)
    }

    private static func walkRefDirectory(_ path: String, depth: Int, _ budget: inout Int) -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return false }
        for name in names {
            budget -= 1
            guard budget >= 0 else { return false }
            let child = join(path, name)
            switch kind(at: child) {
            case .regular, .missing: continue
            case .directory:
                guard depth < maxRefDepth, walkRefDirectory(child, depth: depth + 1, &budget) else { return false }
            default: return false
            }
        }
        return true
    }
    #else
    private static let refOpenFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC

    private static func retrying(_ call: () -> Int32) -> Int32 {
        var descriptor: Int32
        repeat {
            descriptor = call()
        } while descriptor < 0 && errno == EINTR
        return descriptor
    }

    /// Opens `base` and each of `components` below it without following a link (a link or a file there: refused;
    /// absent: nothing to walk), and walks what it reaches.
    private static func walkRefs(_ base: String, _ components: [String], _ budget: inout Int) -> Bool {
        var descriptor = retrying { open(base, refOpenFlags) }
        guard descriptor >= 0 else { return false }
        for component in components {
            let next = retrying { openat(descriptor, component, refOpenFlags) }
            let failure = errno
            _ = close(descriptor)
            guard next >= 0 else { return failure == ENOENT }
            descriptor = next
        }
        return walkRefDirectory(descriptor, depth: 1, &budget)
    }

    /// Walks the directory open at `descriptor` (owned from here: `fdopendir`, then `closedir`).
    private static func walkRefDirectory(_ descriptor: Int32, depth: Int, _ budget: inout Int) -> Bool {
        guard let stream = fdopendir(descriptor) else {
            _ = close(descriptor)
            return false
        }
        defer { _ = closedir(stream) }
        while true {
            errno = 0
            guard let item = readdir(stream) else { return errno == 0 }
            let type = item.pointee.d_type
            let name: [CChar] = withUnsafePointer(to: &item.pointee.d_name) { tuple in
                let raw = UnsafeRawPointer(tuple).assumingMemoryBound(to: CChar.self)
                return Array(UnsafeBufferPointer(start: raw, count: strlen(raw) + 1))
            }
            if name == [0x2E, 0] || name == [0x2E, 0x2E, 0] { continue }
            budget -= 1
            guard budget >= 0 else { return false }
            let found: Kind
            switch type {
            case 4: found = .directory                    // DT_DIR
            case 8: found = .regular                      // DT_REG
            case 0:                                       // DT_UNKNOWN: ask, without following
                var info = stat()
                guard fstatat(dirfd(stream), name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno == ENOENT { continue }       // removed meanwhile
                    return false
                }
                found = kind(ofMode: UInt32(info.st_mode))
            default: return false                         // a link, a FIFO, a socket, a device
            }
            switch found {
            case .regular:
                continue
            case .directory:
                guard depth < maxRefDepth else { return false }
                let child = retrying { openat(dirfd(stream), name, refOpenFlags) }
                if child < 0 {
                    if errno == ENOENT { continue }       // removed meanwhile
                    return false                          // replaced by a link (ELOOP) or a file (ENOTDIR)
                }
                guard walkRefDirectory(child, depth: depth + 1, &budget) else { return false }
            default:
                return false
            }
        }
    }
    #endif

    static func kind(ofMode mode: UInt32) -> Kind {
        switch mode & UInt32(S_IFMT) {
        case UInt32(S_IFDIR): return .directory
        case UInt32(S_IFREG): return .regular
        case UInt32(S_IFLNK): return .link
        default: return .other
        }
    }

    /// `lstat`: never follows a link.
    static func kind(at path: String) -> Kind {
        #if os(Windows)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
            let type = attributes[.type] as? FileAttributeType
        else { return .missing }
        if type == .typeSymbolicLink { return .link }
        if type == .typeDirectory { return .directory }
        if type == .typeRegular { return .regular }
        return .other
        #else
        var info = stat()
        guard Foundation.lstat(path, &info) == 0 else { return errno == ENOENT || errno == ENOTDIR ? .missing : .other }
        return kind(ofMode: UInt32(info.st_mode))
        #endif
    }

    static func join(_ directory: String, _ name: String) -> String {
        directory == "/" ? "/" + name : directory + "/" + name
    }
}
