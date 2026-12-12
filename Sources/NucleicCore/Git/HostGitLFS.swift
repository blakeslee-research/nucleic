import Foundation
@_spi(HostSafety) import HydrangeaHostSafety

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Git LFS (section 3.11).
enum HostGitLFS {
    /// Section 3.11: the augmented search path, filtered; nil when git-lfs is not found.
    static func executable(trust: HostGitTrustSnapshot) -> String? {
        // Decided by the search alone: no process is started (not git, not git-lfs).
        let searchPath = HostGitExecutables.filteredSearchPath(candidateSearchPath(), trust: trust)
        return HostGitExecutables.locate("git-lfs", in: searchPath, trust: trust)
    }

    /// Whether `location` uses LFS (section 3.11).
    static func usesLFS(_ location: HostGitLocation, userPrograms: HostGitUserPrograms) -> Bool {
        // The snapshot (the user's system and global config) or the repository's own config defines `filter.lfs` ...
        guard !userPrograms.lfsFilter.isEmpty || userPrograms.repositoryDefinesLFS else { return false }
        // ... and the repository has LFS objects, or its top-level `.gitattributes` routes files to the filter.
        if HostGitLFSPaths.isDirectory(HostGitLFSPaths.join(location.commonDirectory, "lfs")) { return true }
        guard let workTree = location.workTree else { return false }
        return attributesFileRoutesToLFS(HostGitLFSPaths.join(workTree, ".gitattributes"))
    }

    /// The app's own push forms: `<branch>`, `HEAD:refs/heads/<b>`, `<sha>:refs/heads/<b>`, after `push` and its options.
    /// Round 6d (item 8a, delta review 8 F4): `--end-of-options` ends the options as `--` does (every app push carries it
    /// since round 6b: `push [-u] --end-of-options <remote> HEAD:refs/heads/<b>` in `WorktreeManager.push`, `push -u
    /// --end-of-options origin <branch>` in `openPullRequest` and the app store, `push -u --end-of-options origin
    /// <sha>:refs/heads/<b>`); before, it was an unknown option, so every push in an LFS repository was refused as
    /// "git-lfs missing". The operands are checked as before (`isPlainRemoteName`, `pushSource`): git-lfs is started
    /// with `push <remote> <sources…>` and no end-of-options marker, so none of them may start with `-`.
    /// H3 landing 1b (the origin pin): `allowingAddress` accepts an address (`HostGitOriginPinRules.isURLShaped`) as the
    /// repository operand too, which is what every push of a non-exempt location names; `false` (the default) keeps
    /// the plain-name rule above.
    static func pushSources(
        fromPushArgs args: [String], allowingAddress: Bool = false
    ) -> (remote: String, sources: [String])? {
        guard let verb = verbIndex(of: args), HostPathBytes.same(args[verb], "push") else { return nil }
        var positionals: [String] = []
        var afterDoubleDash = false
        for argument in args[(verb + 1)...] {
            if afterDoubleDash {
                positionals.append(argument)
            } else if HostPathBytes.same(argument, "--") || HostPathBytes.same(argument, "--end-of-options") {
                afterDoubleDash = true
            } else if HostPathBytes.startsWithDash(argument) && !HostPathBytes.same(argument, "-") {
                // Only options that take no value and change nothing about what is pushed.
                guard pushOptions.contains(where: { HostPathBytes.same($0, argument) }) else { return nil }
            } else {
                positionals.append(argument)
            }
        }
        guard positionals.count >= 2,
              isPlainRemoteName(positionals[0]) || (allowingAddress && HostGitOriginPinRules.isURLShaped(positionals[0]))
        else { return nil }
        var sources: [String] = []
        for form in positionals.dropFirst() {
            guard let source = pushSource(ofForm: form) else { return nil }
            if !sources.contains(where: { HostPathBytes.same($0, source) }) { sources.append(source) }
        }
        return (remote: positionals[0], sources: sources)
    }

    /// Round 6d (item 8b, delta review 6's note on `lfs/`): git-lfs writes below `<C>/lfs` at several depths (read in
    /// git-lfs's source, `fs/fs.go` and `locking/locks.go`; there is no git-lfs in the review container):
    /// `lfs/objects/<oid[0:2]>/<oid[2:4]>/<oid>` (the clean filter and `push`'s download-free path: the folders by
    /// `MkdirAll`, which accepts a link to a folder as a folder, the object by a rename from `lfs/tmp`), `lfs/tmp/…`,
    /// `lfs/logs/…`, `lfs/lockcache.db` and `lfs/cache/locks/<refspec…>/{remote,verifiable}` (the push's lock check; a
    /// refspec adds a folder per component). A link at any of those folders would put a write (or a smudge's read)
    /// outside. True when every entry below `<C>/lfs`, at every depth, is a real directory or a regular file (no link, no
    /// FIFO, no device), read through descriptors opened without following a link, within `storageEntryLimit` entries
    /// and 32 levels; an absent `lfs` is true. Round 6e (review A2, A2-4): the resolver no longer walks it on every
    /// inspection; the runner asks `HostGitLocationResolver.lfsStorageRefusal` once per git call that can start git-lfs
    /// inside a root. This entry point is for the runner's LFS step, before git-lfs starts and after it ends.
    static func storageHoldsNoLink(commonDirectory: String) -> Bool {
        HostGitLocationResolver.lfsStorageHoldsNoLink(commonDirectory: commonDirectory)
    }

    /// `storageHoldsNoLink` with what the one walk found (round 6e, A2-4c): nil, `lfsStoreTooLarge` (over
    /// `storageEntryLimit`: M34, `git lfs prune`) or `linkBelowRoot` (a link, a FIFO, a device, too deep, unreadable).
    static func storageRefusal(commonDirectory: String) -> HostGitLocationRefusal? {
        HostGitLocationResolver.lfsStorageCheck(commonDirectory: commonDirectory)
    }

    /// The entries of `<C>/lfs` the walk visits at most; more refuses (an honest repository holds one file per LFS
    /// object plus up to 65,792 folders of the `objects` fan-out: about 142,000 objects reach it). Round 6e: the one
    /// constant M34's text quotes, `HostGitLocationRefusal.lfsStoreEntryLimit`.
    static let storageEntryLimit = HostGitLocationRefusal.lfsStoreEntryLimit

    /// Round 6e (review A2, A2-4b): whether an LFS filter reaches git for a call whose user programs are `userPrograms`
    /// and for which the runner found git-lfs at `gitLFSPath` (nil: not found, or not searched). It mirrors the pairs
    /// `HostGitHardening.prepare` writes (row d3, `lfsPairs`): the user's own `filter.lfs.*` entries are given to git as
    /// they are (whatever program they name), so any of them counts; the repository's own definition is replaced by the
    /// app's `git-lfs` only when git-lfs was found; otherwise the four keys are pinned empty and git cannot start a
    /// filter at all. The repository's own `filter.lfs.*` never reaches git (the pairs override it), and git-lfs is the
    /// only program that writes below `<C>/lfs`. A user's filter driver under ANOTHER name that runs git-lfs (`filter.x`
    /// with `git-lfs filter-process`) is not seen here: a set-up git-lfs never writes (`git lfs install` names
    /// `filter.lfs`), listed in the report. Round 6f (review RB, RB-8; H3-D139): it is now: any filter driver the user's
    /// own files define under another name (`userPrograms.otherFilterDrivers`; its commands reach git through the
    /// profile's global file, and `filter.x.process = git-lfs filter-process` runs git-lfs) counts as well.
    static func filterReachesGit(userPrograms: HostGitUserPrograms, gitLFSPath: String?) -> Bool {
        !userPrograms.lfsFilter.isEmpty || (userPrograms.repositoryDefinesLFS && gitLFSPath != nil)
            || userPrograms.otherFilterDrivers
    }

    /// Round 6e (review A2, A2-4b): whether git, for a call with `args` (the runner's argument list, everything after
    /// `git`), can start a filter, and so git-lfs. Built on the runner's own classification (`HostGitHardening.verbClass`,
    /// section 3.3) rather than a new list:
    /// - a `.read` form starts no filter, except the read forms that may run one (`readFormsThatMayFilter`: `status`,
    ///   `diff`, `diff-files`, `diff-index`, `ls-files`, `blame`, `describe`, `hash-object`, each of which may run the
    ///   clean filter on a file whose stat data does not match the index; and `archive`, which runs the smudge filter on
    ///   what it writes out). A read form with `--textconv`, `--filters` or `--ext-diff` is not `.read` but `.hookFiring`
    ///   (H3-D43), and walks;
    /// - a `.network` verb starts none, but `pull` (a merge or rebase follows the fetch); the LFS push step is the
    ///   runner's own and walks by itself;
    /// - a `.hookFiring` verb starts one, but the ref and object writers that never touch the work tree
    ///   (`refOnlyVerbs`: `update-ref`, `symbolic-ref`, `write-tree`, `mktree`, `pack-refs`, `reflog`, `branch`, `tag`,
    ///   `remote`, `gc`, `repack`, `prune`, `notes`, `replace`), and `read-tree` with no option (round 6g);
    /// - every other verb (checkout, switch, restore, reset, merge, rebase, cherry-pick, revert, stash, add, rm, mv,
    ///   commit, apply, am, `worktree add`/`remove`, `update-index`, `read-tree` with any option, `checkout-index`, `merge-tree`, an
    ///   unknown verb) can, and walks.
    /// A call with no verb has no location and is never asked.
    ///
    /// Round 6f (review RB, RB-7 and S5-4; H3-D139): `merge-tree` walks (under `merge.renormalize`, which the profile
    /// carries from the repository, `merge-tree --write-tree` ran the clean and the smudge filter: E); `archive` is named
    /// as a read form that may filter (E: smudge ran; in the app's classification it already walked as `.hookFiring`,
    /// and now walks whatever its class); `read-tree` walks for `-u` in any spelling git accepts before `--`: `-u` itself
    /// or a single-dash cluster holding the byte `u` (`-mu`, `-um`), never a `--…` long option.
    ///
    /// Round 6g (review RB, RB6f-3; H3-D148): `read-tree` walks for ANY option before `--` (an argument starting with
    /// the byte `-`): a merging `read-tree -m` without `-i` checks the work tree's files against the index, which can run
    /// the clean filter on a racily clean entry, and so may `--reset`, `--prefix=` and options not listed here (an
    /// abbreviation included). Only the plain `read-tree <tree>…` the app runs (NvrsionTrunk) stays quiet.
    /// `readTreeUpdatesTheWorkTree` (the `-u` rule) is the partial-clone gate's (`GitRunner.HostGitArgs
    /// .writesWorkTreeFromObjects`), no longer the walk's. Round 6g (RB6f-5, a stated limit): `submodule` is `.network`
    /// and never walks; no app caller runs `submodule`, and `submodule.recurse` is pinned off (H3-D139 limit).
    static func callMayStartGitLFS(_ args: [String]) -> Bool {
        guard let index = verbIndex(of: args) else { return false }
        let verb = args[index]
        let rest = Array(args[(index + 1)...])
        if readFormsThatMayFilter.contains(where: { HostPathBytes.same($0, verb) }) { return true }
        switch HostGitHardening.verbClass(of: args) {
        case .read:
            return false
        case .network:
            return HostPathBytes.same(verb, "pull")
        case .hookFiring:
            if refOnlyVerbs.contains(where: { HostPathBytes.same($0, verb) }) { return false }
            if HostPathBytes.same(verb, "read-tree") {
                return rest.prefix { $0 != "--" }.contains { HostPathBytes.startsWithDash($0) }
            }
            return true
        }
    }

    /// Round 6f (RB-7, S5-4): `read-tree` with `-u` before `--`, alone or in a cluster of short options (`-mu`), by
    /// bytes. Over-inclusive on purpose (a cluster whose `u` is some option's value would only make the call walk).
    static func readTreeUpdatesTheWorkTree(_ rest: [String]) -> Bool {
        for argument in rest {
            if argument == "--" { return false }
            let bytes = Array(argument.utf8)
            guard bytes.count >= 2, bytes[0] == 0x2D, bytes[1] != 0x2D else { continue }
            if bytes.dropFirst().contains(0x75) { return true }   // `u`
        }
        return false
    }

    /// The read forms that may run a filter: the ones that read work-tree files through git's conversion
    /// (`convert_to_git`, the clean filter) and `archive` (`convert_to_working_tree`, the smudge filter; round 6f, RB-7).
    /// Round 6f: renamed from `readFormsThatConvert`.
    static let readFormsThatMayFilter = [
        "status", "diff", "diff-files", "diff-index", "ls-files", "blame", "describe", "hash-object", "archive",
    ]

    /// The verbs of the `.hookFiring` class that write only refs, objects or the app-owned index, never a work-tree
    /// file, and read none through a filter. Round 6f (RB-7): `merge-tree` removed (it runs filters under
    /// `merge.renormalize`).
    static let refOnlyVerbs = [
        "update-ref", "symbolic-ref", "write-tree", "mktree", "pack-refs", "reflog", "branch", "tag", "remote", "gc",
        "repack", "prune", "notes", "replace",
    ]

    /// The argv and environment for `<abs git-lfs> push <remote> <sources…>` (pins passed as GIT_CONFIG_PARAMETERS).
    static func pushCommand(
        gitLFSPath: String, remote: String, sources: [String], prepared: HostGitPreparedCommand
    ) -> HostGitPreparedCommand {
        // The program is named by its absolute path and the verb is `push`: never `git lfs push`, so that an alias, a
        // `git-lfs` found elsewhere or a repository setting cannot change what runs.
        var environment = prepared.environment
        let pins = configPins(in: prepared.arguments)
        if pins.isEmpty {
            environment.removeValue(forKey: "GIT_CONFIG_PARAMETERS")
        } else {
            // The variable git itself sets for `-c`, so the git calls git-lfs makes see the same pins.
            environment["GIT_CONFIG_PARAMETERS"] = pins.map { singleQuoted($0) }.joined(separator: " ")
        }
        return HostGitPreparedCommand(
            executablePath: gitLFSPath, arguments: ["push", remote] + sources, environment: environment)
    }

    // MARK: Private

    private static let pushOptions: Set<String> = [
        "-u", "--set-upstream", "-q", "--quiet", "-v", "--verbose", "-f", "--force", "--force-with-lease",
        "--no-verify", "--progress", "--no-progress",
        // Landing 1b (S7): every push the app makes at a pin carries it (it changes which refs go, never what an LFS push needs).
        "--no-follow-tags",
    ]

    /// Global options of git that take their value as the next argument (as `GitCredentialPolicy.subcommand` has it).
    private static let globalOptionsWithValue: Set<String> = [
        "-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--super-prefix", "--config-env",
    ]

    private static let attributesLimit = 1024 * 1024

    private static func candidateSearchPath() -> String? {
        #if DEBUG
        if let directories = testSearchPath {
            return directories.joined(separator: HostGitLFSPaths.separator)
        }
        #endif
        return LoginShellPATH.augment(ProcessInfo.processInfo.environment)["PATH"]
    }

    /// The index of the verb, skipping the global options (by bytes, round 6d).
    private static func verbIndex(of args: [String]) -> Int? {
        var index = 0
        while index < args.count {
            guard HostPathBytes.startsWithDash(args[index]) else { return index }
            index += takesValue(args[index]) ? 2 : 1
        }
        return nil
    }

    private static func takesValue(_ option: String) -> Bool {
        globalOptionsWithValue.contains { HostPathBytes.same($0, option) }
    }

    /// The `-c` arguments before the verb, as `key=value` (or a bare `key`).
    private static func configPins(in arguments: [String]) -> [String] {
        var pins: [String] = []
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            guard HostPathBytes.startsWithDash(argument) else { break }
            if HostPathBytes.same(argument, "-c"), index + 1 < arguments.count {
                pins.append(arguments[index + 1])
                index += 2
            } else {
                index += takesValue(argument) ? 2 : 1
            }
        }
        return pins
    }

    private static func singleQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// A remote named the way the app names them: no slash, no colon, nothing that starts an option (first byte).
    private static func isPlainRemoteName(_ name: String) -> Bool {
        guard let first = name.utf8.first, first != 0x2D, first != 0x2E else { return false }
        return name.unicodeScalars.allSatisfy { isASCIIAlphanumeric($0) || $0 == "." || $0 == "_" || $0 == "-" }
    }

    private static func isASCIIAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return true
        default: return false
        }
    }

    /// `<branch>` gives the branch; `HEAD:refs/heads/<b>` gives `HEAD`; `<sha>:refs/heads/<b>` gives the sha.
    /// Cut at the byte `:` (round 6d: a `Character` search misses a colon a combining mark follows).
    private static func pushSource(ofForm form: String) -> String? {
        let bytes = Array(form.utf8)
        guard let colon = bytes.firstIndex(of: 0x3A) else { return isPlainRefName(form) ? form : nil }
        let source = String(decoding: bytes[..<colon], as: UTF8.self)
        let destination = Array(bytes[(colon + 1)...])
        let prefix = Array("refs/heads/".utf8)
        guard destination.starts(with: prefix),
              isPlainRefName(String(decoding: destination[prefix.count...], as: UTF8.self))
        else {
            return nil
        }
        guard HostPathBytes.same(source, "HEAD") || isFullObjectName(source) else { return nil }
        return source
    }

    private static func isFullObjectName(_ text: String) -> Bool {
        guard text.utf8.count == 40 || text.utf8.count == 64 else { return false }
        return text.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
        }
    }

    /// A branch name git accepts, without anything the app does not itself write: no option look-alike, no refspec or
    /// revision syntax, no control character.
    /// Round 6d (item 12, review 10 S5-5): every test by bytes; `hasPrefix("-")`, `contains("..")` and a `Character`
    /// split compared clusters (`-\u{301}x` passed the dash test, `a..\u{301}b` the `..` test).
    private static func isPlainRefName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        func has(_ text: String) -> Bool {
            let needle = Array(text.utf8)
            guard bytes.count >= needle.count else { return false }
            return (0...(bytes.count - needle.count)).contains { bytes[$0..<($0 + needle.count)].elementsEqual(needle) }
        }
        guard let first = bytes.first, let last = bytes.last, bytes != [0x40],
              first != 0x2D, first != 0x2F, first != 0x2B, last != 0x2F, last != 0x2E,
              !bytes.suffix(5).elementsEqual(".lock".utf8), !has(".."), !has("@{"), !has("//")
        else { return false }
        let forbidden: Set<UInt32> = [0x7E, 0x5E, 0x3A, 0x3F, 0x2A, 0x5B, 0x5C]   // ~ ^ : ? * [ \
        guard name.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value != 0x7F && !forbidden.contains($0.value) })
        else { return false }
        return !HostPathBytes.components(bytes: bytes).contains { $0.first == 0x2E }
    }

    /// Whether a top-level `.gitattributes` has a line with the attribute `filter=lfs`. An unreadable file (a link, a
    /// FIFO, an oversize file) counts as routing to LFS: the user's `filter.lfs` is defined, and refusing to push without
    /// git-lfs is the safe reading of a file the app cannot read.
    private static func attributesFileRoutesToLFS(_ path: String) -> Bool {
        let data: Data
        do {
            data = try SessionFileOpen.readRegularFile(path, limit: attributesLimit)
        } catch let failure as SessionFileOpen.Failure {
            return !failure.isMissing
        } catch {
            return true
        }
        // By bytes (round 6e, A2-2's sweep), as git's attribute parser reads the file: lines cut at `\n` (a `\r` before
        // it is white space to git as well), tokens at space, tab and `\r`. A `Character` split missed a space that a
        // preceding prepended mark (U+0600) joined into one cluster, so `x\u{600} filter=lfs`, which git routes to the
        // filter, read as no route here and the push ran without git-lfs.
        let filter = Array("filter=lfs".utf8)
        for line in [UInt8](data).split(separator: 0x0A, omittingEmptySubsequences: true) {
            let tokens = line.split(omittingEmptySubsequences: true) { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }
            guard let first = tokens.first, first.first != 0x23 else { continue }
            if tokens.dropFirst().contains(where: { $0.elementsEqual(filter) }) { return true }
        }
        return false
    }
}

/// Part R5 (section 3.11).
extension HostGitLFS {
    /// As `pushCommand(gitLFSPath:remote:sources:prepared:)`, with `GIT_COMMON_DIR` set to `readLocation.commonDirectory`,
    /// so git-lfs reads `S/config` instead of the repository's config. Every push with a location has a profile, so the
    /// runner uses this form for it; the plain form remains for a push with no location (LOG8 `profile=`).
    static func pushCommand(
        gitLFSPath: String, remote: String, sources: [String], prepared: HostGitPreparedCommand,
        readLocation: HostGitReadLocation
    ) -> HostGitPreparedCommand {
        let plain = pushCommand(gitLFSPath: gitLFSPath, remote: remote, sources: sources, prepared: prepared)
        var environment = plain.environment
        environment["GIT_COMMON_DIR"] = readLocation.commonDirectory
        return HostGitPreparedCommand(
            executablePath: plain.executablePath, arguments: plain.arguments, environment: environment)
    }

    /// Checks the LFS endpoints a push to `remote` would use (the tree's `.lfsconfig` and the carried URL keys of the
    /// app-owned directory): each must use `https`, `ssh` or `http`. Throws `HostGitRefusal.gitLFSMissing` after writing
    /// LOG9 with `reason=endpoint` and posting `.lfsMissing` with `detail: "endpoint"`. Starts no process.
    /// H3 landing 1b (the origin pin, C4): with `pinned` set, the URLs checked are exactly the two the call pins
    /// (`lfs.url` and `lfs.pushurl`); the carried keys and `.lfsconfig` no longer choose anything. Nil: today's reading.
    static func checkEndpoints(
        location: HostGitLocation, readLocation: HostGitReadLocation, remote: String, trust: HostGitTrustSnapshot,
        pinned: HostGitLFSEndpointPin? = nil
    ) throws {
        // Round 6e (review A2, A2-2): inside a root (or a location found inside one earlier in this run) the forms git-lfs
        // may take as a local path once something exists there are refused too (`HostGitLFSEndpoints.isAllowed`).
        let insideRoot = HostGitLocationResolver.appliesInsideRootChecks(to: location, trust: trust)
        let checked: [String]? = pinned.map { [$0.url, $0.pushURL] }
            ?? endpointURLs(location: location, readLocation: readLocation, remote: remote, trust: trust)
        guard let urls = checked,
              endpointSchemesAllowed(urls, insideRoot: insideRoot)
        else {
            // The line and the notice carry the short repository hash and the fixed code, never a URL, host or path.
            let hash = HostGitNotices.repositoryHash(commonDirectory: location.commonDirectory)
            HostGitNotices.log("hostgit.lfs.missing repo=\(hash) reason=endpoint", dedupeKey: nil)
            HostGitNotices.post(HostGitNotice(
                kind: .lfsMissing, commonDirectory: location.commonDirectory, workTree: location.workTree,
                redactedKeys: [], verb: "push", detail: "endpoint"))
            throw HostGitRefusal.gitLFSMissing
        }
    }

    /// H3 landing 1b (D-6): the Git LFS server the work tree's `.lfsconfig` names (`lfs.url`, and `lfs.pushurl` when it has
    /// one), read as data (no link followed, at most 64 KiB, as git config text); nil when the file is missing,
    /// unreadable, malformed or names no `lfs.url`. The values are the file's own and may hold a password: callers pass
    /// them through `HostGitOriginPinRules` before they store or show anything.
    static func lfsConfigServer(workTree: String) -> (url: String, pushURL: String?)? {
        guard let data = try? SessionFileOpen.readRegularFile(
                  HostGitLFSPaths.join(workTree, ".lfsconfig"), limit: 64 * 1024),
              let entries = try? HostGitLFSConfigParser.parse(data)
        else { return nil }
        let urls = entries.filter { $0.section == "lfs" && $0.subsection == nil && $0.name == "url" }
        let pushURLs = entries.filter { $0.section == "lfs" && $0.subsection == nil && $0.name == "pushurl" }
        guard let url = urls.last?.value, !url.isEmpty else { return nil }
        return (url, pushURLs.last?.value.flatMap { $0.isEmpty ? nil : $0 })
    }

    /// True when every URL uses `https`, `ssh` (also the `host:path` form) or `http`; with `insideRoot`, none is a form
    /// git-lfs may take as a local path (round 6e, A2-2). Pure.
    static func endpointSchemesAllowed(_ urls: [String], insideRoot: Bool) -> Bool {
        urls.allSatisfy { isAllowedEndpoint($0, insideRoot: insideRoot) }
    }
}

#if DEBUG
extension HostGitLFS {
    /// Tests only: when set, `executable(trust:)` searches these directories (filtered as ever by
    /// `HostGitExecutables.filteredSearchPath`) instead of the augmented search path; an empty array finds nothing.
    @TaskLocal static var testSearchPath: [String]?

    /// Tests only (round 6e): a smaller bound for the walk of `<C>/lfs`, so the bound's own refusal (`lfsStoreTooLarge`)
    /// can be reached without 200,000 files. Nil: `storageEntryLimit`. Release: compiled out.
    @TaskLocal static var testStorageEntryLimit: Int?
}
#endif

extension HostGitLFS {
    /// The bound the walk of `<C>/lfs` uses: `storageEntryLimit`, or in a DEBUG build a test's smaller one.
    static var walkEntryLimit: Int {
        #if DEBUG
        if let limit = testStorageEntryLimit { return limit }
        #endif
        return storageEntryLimit
    }
}

// MARK: - Private helpers

/// The few path operations of this file.
private enum HostGitLFSPaths {
    #if os(Windows)
    static let separator = ";"
    #else
    static let separator = ":"
    #endif

    static func join(_ directory: String, _ name: String) -> String {
        directory.utf8.last == HostPathBytes.slash ? directory + name : directory + "/" + name
    }

    /// A directory by `lstat`: a link to one is not one.
    static func isDirectory(_ path: String) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return false }
        return (attributes[.type] as? FileAttributeType) == .typeDirectory
    }

    static func realPath(_ path: String) -> String? {
        #if os(Windows)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        #else
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        // Not valid UTF-8: nil (round 6d), never a replacement character.
        return HostPathBytes.validUTF8(UnsafeBufferPointer(start: resolved, count: strlen(resolved)).map {
            UInt8(bitPattern: $0)
        })
        #endif
    }
}

/// Section 3.11, "LFS endpoints": which URLs git-lfs would contact for a push to a remote, and whether each is one the app
/// contacts. Reads two files and starts nothing.
private enum HostGitLFSEndpoints {
    static let allowedSchemes: Set<String> = ["https", "ssh", "http"]
    static let lfsConfigLimit = 64 * 1024
    static let profileConfigLimit = 4 * 1024 * 1024

    /// Every URL a push to `remote` could use, after the carried `insteadOf` rewrites: from `S/config` (the carried keys,
    /// as data) and the tree's `.lfsconfig`, the keys `lfs.url`, `lfs.pushurl` and, for `remote`, `url`, `pushurl`,
    /// `lfsurl` and `lfspushurl`. Nil when a file cannot be read as it should be (a link, a FIFO, over the limit,
    /// unparseable) or a URL key has no value: the caller refuses then, like a bad endpoint.
    static func urls(
        location: HostGitLocation, readLocation: HostGitReadLocation, remote: String, trust: HostGitTrustSnapshot
    ) -> [String]? {
        var entries: [HostGitLFSConfigEntry] = []

        // `S/config` is the app's own; one that lies inside an agent-writable root is not.
        let profile = readLocation.commonDirectory
        guard let resolvedProfile = HostGitLFSPaths.realPath(profile),
              !trust.isInsideAgentWritableRoot(profile), !trust.isInsideAgentWritableRoot(resolvedProfile)
        else { return nil }
        guard let carried = read(HostGitLFSPaths.join(profile, "config"), limit: profileConfigLimit, missingIsEmpty: false)
        else { return nil }
        entries += carried

        // The tree's `.lfsconfig` is the agent's: read without following a link, bounded, as git config text.
        if let workTree = location.workTree {
            guard let tree = read(HostGitLFSPaths.join(workTree, ".lfsconfig"), limit: lfsConfigLimit, missingIsEmpty: true)
            else { return nil }
            entries += tree
        }

        var urls: [String] = []
        var rewrites: [(prefix: String, base: String)] = []
        var pushRewrites: [(prefix: String, base: String)] = []
        for entry in entries {
            switch entry.section {
            case "lfs":
                guard entry.subsection == nil, entry.name == "url" || entry.name == "pushurl" else { continue }
                guard let value = entry.value else { return nil }
                if !value.isEmpty { urls.append(value) }
            case "remote":
                // By bytes (round 6e, A2-2's sweep): `==` takes canonically equivalent subsections as one (`\u{212A}x`
                // for `Kx`), which only checked more; git compares the bytes.
                guard HostPathBytes.same(entry.subsection, remote),
                      ["url", "pushurl", "lfsurl", "lfspushurl"].contains(entry.name)
                else { continue }
                guard let value = entry.value else { return nil }
                if !value.isEmpty { urls.append(value) }
            case "url":
                guard let base = entry.subsection, let value = entry.value, !value.isEmpty else { continue }
                if entry.name == "insteadof" {
                    rewrites.append((prefix: value, base: base))
                } else if entry.name == "pushinsteadof" {
                    pushRewrites.append((prefix: value, base: base))
                }
            default:
                continue
            }
        }

        // git applies `insteadOf` to a fetch URL and `pushInsteadOf` to a push URL; both are checked, so a rewrite that
        // only one of them makes cannot hide a local path.
        var result: [String] = []
        for url in urls {
            result.append(rewritten(url, using: rewrites) ?? url)
            if let pushed = rewritten(url, using: pushRewrites) { result.append(pushed) }
        }
        return result
    }

    /// `nil` when the file is unreadable or hostile; an absent file is `[]` when `missingIsEmpty`.
    private static func read(_ path: String, limit: Int, missingIsEmpty: Bool) -> [HostGitLFSConfigEntry]? {
        let data: Data
        do {
            data = try SessionFileOpen.readRegularFile(path, limit: limit)
        } catch let failure as SessionFileOpen.Failure {
            return failure.isMissing && missingIsEmpty ? [] : nil
        } catch {
            return nil
        }
        return try? HostGitLFSConfigParser.parse(data)
    }

    /// The longest matching `insteadOf` prefix replaced by its base; nil when none matches.
    private static func rewritten(_ url: String, using rules: [(prefix: String, base: String)]) -> String? {
        var best: (prefix: String, base: String)?
        for rule in rules where url.utf8.starts(with: rule.prefix.utf8) {
            if best == nil || rule.prefix.utf8.count > best!.prefix.utf8.count { best = rule }
        }
        guard let best else { return nil }
        return best.base + String(decoding: Array(url.utf8.dropFirst(best.prefix.utf8.count)), as: UTF8.self)
    }

    /// A byte Go's `url.Parse` accepts in a scheme after its first letter (`getScheme`): letters, digits, `+`, `-`, `.`.
    private static func isSchemeByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2B, 0x2D, 0x2E: return true
        default: return false
        }
    }

    private static func isASCIILetter(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
    }

    private static func lowered(_ byte: UInt8) -> UInt8 {
        byte >= 0x41 && byte <= 0x5A ? byte + 0x20 : byte
    }

    /// The schemes git-lfs's `NewEndpoint` (`lfsapi/endpoint_finder.go`, main, read on GitHub) takes as a network
    /// endpoint without looking at the file system: `ssh`, `git+ssh`, `ssh+git` (SSH), `http`, `https`, `git` (the git
    /// protocol, rewritten by `lfs.gitprotocol`). `file` is a local endpoint; any other scheme is looked up with
    /// `os.Stat` first.
    private static let networkSchemesOfGitLFS: [String] = ["ssh", "git+ssh", "ssh+git", "http", "https", "git"]

    /// `https://`, `ssh://` and `http://` URLs, and the scp-like `host:path` form; nothing else: not `file:`, not a path,
    /// not `git://`, not a transport helper (`ext::`).
    ///
    /// Round 6e (review A2, A2-2): every test on the URL's BYTES. Before, the slash test was a `Character` search: a `/`
    /// followed by a combining mark is one grapheme cluster, so `x/` + U+0301 + `:/../../../victim` passed as the host
    /// `x/´` of an scp-like URL, and git-lfs took it as a LOCAL path (an agent creates the folder `x/´:` in the work
    /// tree): pushed LFS objects would have landed in another repository's store. Now:
    /// - any byte outside printable ASCII without the space (0x21 to 0x7E) is refused. A host with a non-ASCII name is
    ///   written in its ASCII form (`xn--…`) in a URL, a non-ASCII path percent-encoded in a URL with a scheme; what an
    ///   honest user loses is an scp-like `host:path` whose path holds a non-ASCII character or a space, which cannot be
    ///   encoded (written as an `ssh://` URL it works);
    /// - the scheme before `://` is cut and compared by bytes (ASCII case folded, as Go's parser lowers it);
    /// - the scp-like form needs a host with no byte `/` before the first byte `:`;
    /// - with `insideRoot` (the location lies inside an agent-writable root), also refused is every form git-lfs looks up
    ///   with `os.Stat` and takes as a LOCAL path when something exists there, relative to git-lfs's working directory,
    ///   the work tree, which the agent writes (`gitLFSMayStat`). What remains is the scp-like form git-lfs can only take
    ///   as SSH: `user@host:path`, `[host]:path`, a host that starts with a digit. An honest user loses, inside a root,
    ///   the scp-like form without a user (`example.com:team/repo.git`, an ssh alias `myhost:repo`): written as
    ///   `git@example.com:team/repo.git` or `ssh://example.com/team/repo.git` it works.
    static func isAllowed(_ url: String, insideRoot: Bool) -> Bool {
        let bytes = Array(url.utf8)
        guard let first = bytes.first, first != 0x2D, bytes.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else { return false }
        let separator = Array("://".utf8)
        if bytes.count >= separator.count,
           let at = (0...(bytes.count - separator.count)).first(where: { bytes[$0..<($0 + 3)].elementsEqual(separator) })
        {
            let scheme = bytes[..<at]
            guard let head = scheme.first, isASCIILetter(head), scheme.allSatisfy({ isSchemeByte($0) }) else { return false }
            let name = String(decoding: scheme.map(lowered), as: UTF8.self)
            return allowedSchemes.contains { HostPathBytes.same($0, name) }
        }
        if bytes.count >= 5, bytes[0..<5].map(lowered).elementsEqual("file:".utf8) { return false }
        // scp-like: `[user@]host:path`, with no slash before the first colon (otherwise a local path), a host, and not
        // `<helper>::<address>`.
        let host: ArraySlice<UInt8>
        let rest: ArraySlice<UInt8>
        if first == 0x5B {   // `[`
            guard let close = bytes.firstIndex(of: 0x5D), close + 1 < bytes.count, bytes[close + 1] == 0x3A else {
                return false
            }
            host = bytes[...close]
            rest = bytes[(close + 2)...]
        } else {
            guard let colon = bytes.firstIndex(of: 0x3A) else { return false }
            host = bytes[..<colon]
            rest = bytes[(colon + 1)...]
            guard !host.contains(0x2F) else { return false }
        }
        guard !host.isEmpty, rest.first != 0x3A else { return false }
        if insideRoot, gitLFSMayStat(bytes) { return false }
        return true
    }

    /// Whether git-lfs's `NewEndpoint` would ask `os.Stat` about this text (no `://`) and take it as a local path when
    /// something exists there. It mirrors Go's `url.Parse`: `getScheme` reads a scheme when the text starts with a letter
    /// and only letters, digits, `+`, `-` and `.` come before the first `:`; then git-lfs stats every scheme but its
    /// network ones (a `<scheme>::` helper is refused by the caller). With no scheme, `url.Parse` fails when the text
    /// before its first `/` holds a `:` ("first path segment in URL cannot contain colon"), and git-lfs takes the text as
    /// a bare SSH URL; otherwise it parses as a path and git-lfs stats it. Erring towards "may stat" only refuses more.
    static func gitLFSMayStat(_ bytes: [UInt8]) -> Bool {
        if let head = bytes.first, isASCIILetter(head) {
            var index = 1
            while index < bytes.count, isSchemeByte(bytes[index]) { index += 1 }
            if index < bytes.count, bytes[index] == 0x3A {
                let scheme = String(decoding: bytes[..<index].map(lowered), as: UTF8.self)
                return !networkSchemesOfGitLFS.contains { HostPathBytes.same($0, scheme) }
            }
        }
        let firstSegment = bytes.prefix { $0 != 0x2F }
        return !firstSegment.contains(0x3A)
    }
}

private extension HostGitLFS {
    static func endpointURLs(
        location: HostGitLocation, readLocation: HostGitReadLocation, remote: String, trust: HostGitTrustSnapshot
    ) -> [String]? {
        HostGitLFSEndpoints.urls(location: location, readLocation: readLocation, remote: remote, trust: trust)
    }

    static func isAllowedEndpoint(_ url: String, insideRoot: Bool) -> Bool {
        HostGitLFSEndpoints.isAllowed(url, insideRoot: insideRoot)
    }
}

/// One entry of a git config file: the section and the name lowercased, the subsection as written (case-sensitive; the
/// legacy `[section.sub]` form lowercased, as git does); a `nil` value is an entry with no `=`.
private struct HostGitLFSConfigEntry {
    let section: String
    let subsection: String?
    let name: String
    let value: String?
}

/// The syntax of git's config parser (`config.c`'s `git_parse_source`), on bytes: a header and a key on one line, CRLF
/// line ends, quotes, the escapes `\n`, `\t`, `\b`, `\\` and `\"`, a `\` at a line's end as a continuation, `;` and `#`
/// comments, bare keys. Anything else (a byte-order mark, a NUL outside a comment, an unknown escape, a key before a
/// section) throws, which the caller treats as a refusal.
private enum HostGitLFSConfigParser {
    struct Malformed: Error {}

    private struct Cursor {
        let bytes: [UInt8]
        var index = 0
        var atEnd = false

        /// git's `get_next_char`: CRLF reads as LF, and the end of the input reads as LF with `atEnd` set.
        mutating func next() -> UInt8 {
            guard index < bytes.count else {
                atEnd = true
                return 0x0A
            }
            var byte = bytes[index]
            index += 1
            if byte == 0x0D, index < bytes.count, bytes[index] == 0x0A {
                index += 1
                byte = 0x0A
            }
            return byte
        }
    }

    static func parse(_ data: Data) throws -> [HostGitLFSConfigEntry] {
        let bytes = [UInt8](data)
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { throw Malformed() }
        var cursor = Cursor(bytes: bytes)
        var entries: [HostGitLFSConfigEntry] = []
        var stem: (section: String, subsection: String?)?
        var comment = false
        while true {
            let byte = cursor.next()
            if byte == 0x0A {
                if cursor.atEnd { return entries }
                comment = false
                continue
            }
            if comment { continue }
            if isSpace(byte) { continue }
            if byte == 0x23 || byte == 0x3B {
                comment = true
                continue
            }
            if byte == 0x00 { throw Malformed() }
            if byte == 0x5B {
                stem = try header(&cursor)
                continue
            }
            guard isAlpha(byte), let current = stem else { throw Malformed() }
            var name: [UInt8] = [lowered(byte)]
            var next = cursor.next()
            while !cursor.atEnd, isKeyCharacter(next) {
                name.append(lowered(next))
                next = cursor.next()
            }
            while next == 0x20 || next == 0x09 { next = cursor.next() }
            var value: String?
            if next != 0x0A {
                guard next == 0x3D else { throw Malformed() }
                value = try parseValue(&cursor)
            }
            entries.append(HostGitLFSConfigEntry(
                section: current.section, subsection: current.subsection,
                name: String(decoding: name, as: UTF8.self), value: value))
        }
    }

    /// After the `[`: `[name]`, `[name "sub"]` (a subsection with `\` escaping the next byte) or the legacy `[name.sub]`.
    private static func header(_ cursor: inout Cursor) throws -> (section: String, subsection: String?) {
        var base: [UInt8] = []
        while true {
            var byte = cursor.next()
            if cursor.atEnd { throw Malformed() }
            if byte == 0x5D {
                guard !base.isEmpty else { throw Malformed() }
                let text = String(decoding: base, as: UTF8.self)
                guard let dot = text.firstIndex(of: ".") else { return (section: text, subsection: nil) }
                return (section: String(text[..<dot]), subsection: String(text[text.index(after: dot)...]))
            }
            if isSpace(byte) {
                guard !base.isEmpty else { throw Malformed() }
                repeat {
                    if byte == 0x0A { throw Malformed() }
                    byte = cursor.next()
                } while isSpace(byte)
                guard byte == 0x22 else { throw Malformed() }
                var subsection: [UInt8] = []
                while true {
                    var inner = cursor.next()
                    if inner == 0x0A { throw Malformed() }
                    if inner == 0x22 { break }
                    if inner == 0x5C {
                        inner = cursor.next()
                        if inner == 0x0A { throw Malformed() }
                    }
                    subsection.append(inner)
                }
                guard cursor.next() == 0x5D else { throw Malformed() }
                return (
                    section: String(decoding: base, as: UTF8.self),
                    subsection: String(decoding: subsection, as: UTF8.self))
            }
            guard isKeyCharacter(byte) || byte == 0x2E else { throw Malformed() }
            base.append(lowered(byte))
        }
    }

    /// After the `=`: git's `parse_value`.
    private static func parseValue(_ cursor: inout Cursor) throws -> String {
        var value: [UInt8] = []
        var quote = false
        var comment = false
        var space = 0
        while true {
            var byte = cursor.next()
            if byte == 0x0A {
                if quote { throw Malformed() }
                return String(decoding: value, as: UTF8.self)
            }
            if comment { continue }
            if byte == 0x00 { throw Malformed() }
            if isSpace(byte) && !quote {
                if !value.isEmpty { space += 1 }
                continue
            }
            if !quote && (byte == 0x3B || byte == 0x23) {
                comment = true
                continue
            }
            if space > 0 {
                value.append(contentsOf: [UInt8](repeating: 0x20, count: space))
                space = 0
            }
            if byte == 0x5C {
                byte = cursor.next()
                switch byte {
                case 0x0A: continue
                case 0x74: byte = 0x09
                case 0x62: byte = 0x08
                case 0x6E: byte = 0x0A
                case 0x5C, 0x22: break
                default: throw Malformed()
                }
                value.append(byte)
                continue
            }
            if byte == 0x22 {
                quote.toggle()
                continue
            }
            value.append(byte)
        }
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    private static func isAlpha(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
    }

    private static func isKeyCharacter(_ byte: UInt8) -> Bool {
        isAlpha(byte) || (byte >= 0x30 && byte <= 0x39) || byte == 0x2D
    }

    private static func lowered(_ byte: UInt8) -> UInt8 {
        byte >= 0x41 && byte <= 0x5A ? byte + 0x20 : byte
    }
}
