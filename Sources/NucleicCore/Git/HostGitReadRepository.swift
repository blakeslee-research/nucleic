import Foundation
@_spi(HostSafety) import HydrangeaHostSafety

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
#if DEBUG
import Synchronization
#endif

/// The builder of the app-owned profile `S` (section 3.12.2).
enum HostGitReadRepository {
    /// The `S` of `location`'s git directory (`HostGitProfile.profileDirectory(commonDirectory:adminDirectoryName:dataRoot:)`
    /// with the name from `HostGitProfile.listedAdminDirectoryName`), with the entries of 3.12.2 (every link, the copies,
    /// `config`, `config.worktree-carried` when needed, and `global`), built into a temporary sibling and renamed into place
    /// by one actor per common directory, or refreshed when a stamp changed (its own stamps included: the admin directory's
    /// identity and its `config.worktree`); each build or refresh also runs `HostGitProfile.sweep`.
    /// `keepsRepositoryPrograms` carries the keys of 3.6.6. A failure is logged (LOG13) and returned.
    static func readLocation(
        for location: HostGitLocation, userPrograms: HostGitUserPrograms, trust: HostGitTrustSnapshot,
        keepsRepositoryPrograms: Bool, dataRoot: URL,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async -> Result<HostGitReadLocation, HostGitProfileFailure> {
        let hash = HostGitNotices.repositoryHash(commonDirectory: location.commonDirectory)
        let key = HostGitProfile.repositoryKey(commonDirectory: location.commonDirectory)
        // The builder runs under the repository's lock; nothing inside takes it again (it is not reentrant). The file
        // lock's context is taken before the in-process wait (round 6d, item 6): one deadline for both waits.
        let lockContext = HostGitRepositoryFileLock.Context.current
        #if DEBUG
        // Tests only (`HostGitRepositoryLock.testReentryHook`): a re-entrant request fails here instead of at `withLock`.
        if let hook = HostGitRepositoryLock.testReentryHook,
           HostGitRepositoryLock.forRepository(hash: key).isHeldByCurrentTask
        {
            hook(hash)
            return .failure(.buildFailed)
        }
        #endif
        // Round 6f (integration 5a open item d; H3-D134): the in-process wait ends at the same one deadline
        // (`lockContext.started` plus its bound); not handed the lock by then is `repositoryBusy` (M26).
        let outcome: Result<BuiltProfile, HostGitProfileFailure>
        do {
            outcome = try await HostGitRepositoryLock.forRepository(hash: key).withLock(
                until: lockContext.deadline
            ) {
                await ProfileBuilder.run(
                    location: location, userPrograms: userPrograms, trust: trust,
                    keepsRepositoryPrograms: keepsRepositoryPrograms, dataRoot: dataRoot, lockContext: lockContext,
                    probe: probe)
            }
        } catch {
            outcome = .failure(.repositoryBusy)
        }
        switch outcome {
        case .success(let built):
            if let event = built.event {
                // LOG13 (section 3.13): counts only, never a key's name.
                HostGitNotices.log(
                    "hostgit.read.profile repo=\(hash) event=\(event) reason=\(built.reason) dropped=\(built.dropped)",
                    dedupeKey: nil)
            }
            return .success(built.location)
        case .failure(let failure):
            HostGitNotices.log(
                "hostgit.read.profile repo=\(hash) event=fallback reason=\(failure.rawValue) dropped=0", dedupeKey: nil)
            return .failure(failure)
        }
    }

    /// Round 6d (item 9, honest-use review T6): the extension that made the last build of `commonDirectory`'s profile in
    /// this process fail with `HostGitProfileFailure.unknownExtension`, as `extensions.<name>` (lower case, as git lists
    /// it); nil when none was recorded or the extension had a subsection. For the poster of that failure: it puts the key
    /// in the notice's `redactedKeys` (the banner shows the name only when it is 1 to 40 plain characters,
    /// `HostGitNoticeTexts.extensionName(in:)`) and throws `HostGitRefusal.unknownExtension(name:repositoryHash:)` with
    /// the part after `extensions.`. Never a value.
    static func unknownExtensionKey(commonDirectory: String) async -> String? {
        await UnknownExtensionNames.shared.name(commonDirectory: commonDirectory).map { "extensions." + $0 }
    }

    /// Round 6d (item 5, delta review 7 F1): the user's effective excludes and attributes files as git finds them when its
    /// config names none: `$XDG_CONFIG_HOME/git/<ignore|attributes>` when `XDG_CONFIG_HOME` is set and not empty, else
    /// `$HOME/.config/git/<…>` when `HOME` is set and not empty, else none (git's `xdg_config_home_for`, measured on
    /// 2.47.3: an empty `XDG_CONFIG_HOME` falls back to `HOME`; a configured value, even an empty one or a missing file,
    /// is used instead and the default is not read). `file` is `ignore` or `attributes`.
    static func defaultUserFile(_ file: String, environment: [String: String]) -> String? {
        if let xdg = environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            return ProfilePaths.lexical(xdg + "/git/" + file)
        }
        if let home = environment["HOME"], !home.isEmpty {
            return ProfilePaths.lexical(home + "/.config/git/" + file)
        }
        return nil
    }

    /// Round 6e (review A2, A2-3 and A2-7): what the profile builder decides for the user's own `keyName`
    /// (`core.excludesfile` or `core.attributesfile`) given the user's entries `users`: `usersExcludesInsideRoot` (M27)
    /// when the effective file lies inside an agent-writable root, its deepest existing ancestor resolved when it does
    /// not exist yet; `usersExcludesFileForm` or `usersAttributesFileForm` (M35) when the configured value cannot be
    /// placed; nil when staging stays available. The builder's own functions (`ProfileBuilder.effectiveUserFile`,
    /// `isUsersFileInsideARoot`), with the default file from `userFileEnvironment`; pure but for `lstat` and `realpath`.
    static func usersFileDecision(
        _ keyName: String, users: [HostGitKeyValue], trust: HostGitTrustSnapshot
    ) -> HostGitProfileFailure? {
        guard let entry = ProfileBuilder.userFileKeys.first(where: { $0.0 == keyName }) else { return nil }
        switch ProfileBuilder.effectiveUserFile(keyName, defaultName: entry.1, users: users) {
        case .none: return nil
        case .unplaceable: return ProfileBuilder.unplaceableFailure(keyName)
        case .path(let path):
            return ProfileBuilder.isUsersFileInsideARoot(path, trust: trust) ? .usersExcludesInsideRoot : nil
        }
    }

    /// The environment `defaultUserFile` reads: the process's own, which git inherits (`HOME`, `XDG_CONFIG_HOME`).
    static var userFileEnvironment: [String: String] {
        #if DEBUG
        if let override = testUserFileEnvironment ?? testUserFileEnvironmentProcessDefault { return override }
        #endif
        return ProcessInfo.processInfo.environment
    }

    /// Round 6h (review Y, Y6g-3 (a); H3-D169): the largest repository `config` and `config.worktree` the builder reads
    /// (1 MiB, `ProfileBuilder.configLimit`). Inside agent-writable roots the resolver refuses a larger one before any
    /// git call (`ResolverNames.exceedsConfigLimit`), so the listings and the programs probe never read it.
    static let repositoryConfigLimit = 1 << 20

    #if DEBUG
    /// Tests only: `HOME` and `XDG_CONFIG_HOME` as `defaultUserFile` sees them (the process environment cannot be set per
    /// task). Nil: the process default below, else the process's own. Release: compiled out.
    @TaskLocal static var testUserFileEnvironment: [String: String]?

    /// Integration round 5a (assigned item a): the process default of `testUserFileEnvironment`, read when no task binds
    /// it. nil (the initial state): the process's own environment. The test bundle's process guards set it once, to an
    /// empty home and no `XDG_CONFIG_HOME`, so that no suite's profile names the developer's own excludes or attributes
    /// file unless it binds the seam itself.
    static var testUserFileEnvironmentProcessDefault: [String: String]? {
        get { userFileEnvironmentDefault.withLock { $0 } }
        set { userFileEnvironmentDefault.withLock { $0 = newValue } }
    }
    private static let userFileEnvironmentDefault = Mutex<[String: String]?>(nil)
    #endif

    /// `<dataRoot>/host-git/global`: the user's carried keys only, for the no-location calls of 3.3.
    static func noLocationGlobal(
        userPrograms: HostGitUserPrograms, trust: HostGitTrustSnapshot, dataRoot: URL,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async throws -> String {
        do {
            // A name that is not 16 hex digits, so it never shares a lock with a repository or meets the launch sweep.
            return try await HostGitRepositoryLock.forRepository(hash: "global").withLock {
                try await ProfileBuilder.writeNoLocationGlobal(
                    userPrograms: userPrograms, trust: trust, dataRoot: dataRoot, probe: probe)
            }
        } catch {
            let failure = (error as? HostGitProfileFailure) ?? .buildFailed
            HostGitNotices.log(
                "hostgit.read.profile repo=- event=fallback reason=\(failure.rawValue) dropped=0", dedupeKey: nil)
            throw failure
        }
    }

    /// The name of the file `S/config` includes for the git directory's own carried `config.worktree` keys.
    static let worktreeKeysFileName = "config.worktree-carried"

    /// Pure: the `S/config` text: `core.bare` (`true` when `isBare`, else `false`), the carried repository entries of
    /// `<C>/config` and, when exempt, the entries of 3.6.6, every value quoted and escaped as 3.12.2 says and a `nil` value
    /// written as a bare name; then `[include] path = <worktreeKeysFileName>` when `includesWorktreeKeys`. Throws
    /// `HostGitProfileFailure.unwritableEntry` for an entry git's syntax cannot hold safely.
    static func configText(
        carried: [HostGitKeyValue], exemptEntries: [HostGitKeyValue], isBare: Bool, includesWorktreeKeys: Bool
    ) throws -> String {
        try ProfileText.render(ProfileText.configEntries(
            carried: carried, exemptEntries: exemptEntries, isBare: isBare, includesWorktreeKeys: includesWorktreeKeys))
    }

    /// Pure: the text of `S/config.worktree-carried`, the git directory's own carried `config.worktree` entries, escaped and
    /// throwing as `configText`.
    static func worktreeKeysText(_ carried: [HostGitKeyValue]) throws -> String {
        try ProfileText.render(ProfileText.worktreeEntries(carried))
    }

    /// Pure: the `S/global` text: the user's carried entries (system, then global), the user's driver definitions, the
    /// user's LFS filter and, when exempt, the user's entries of 3.6.6; escaped and throwing as `configText`.
    static func globalText(
        carried: [HostGitKeyValue], userDrivers: [HostGitKeyValue], lfsFilter: [HostGitKeyValue],
        exemptEntries: [HostGitKeyValue]
    ) throws -> String {
        try ProfileText.render(ProfileText.globalEntries(
            carried: carried, userDrivers: userDrivers, lfsFilter: lfsFilter, exemptEntries: exemptEntries))
    }

    /// Pure: `"<value>"` with `\`, `"`, newline, tab and backspace escaped as git's parser reads them; nil for a NUL.
    static func quotedValue(_ value: String) -> String? {
        var quoted = "\""
        // Unicode scalars, not characters: "\r\n" is one Character, and a lone CR must stay a CR.
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\u{0}": return nil
            case "\\": quoted += "\\\\"
            case "\"": quoted += "\\\""
            case "\n": quoted += "\\n"
            case "\t": quoted += "\\t"
            case "\u{8}": quoted += "\\b"
            default: quoted.unicodeScalars.append(scalar)
            }
        }
        return quoted + "\""
    }

    /// Pure: the entries of `git config --null --list` output; an entry is split at its first newline only when it has
    /// one, and an entry with none is valueless (`value == nil`).
    static func parseListing(_ output: [UInt8]) -> [HostGitKeyValue] {
        var entries: [HostGitKeyValue] = []
        var start = 0
        // Only NUL-terminated records count: a trailing piece with no NUL (output cut short) is not an entry.
        for index in output.indices where output[index] == 0 {
            let record = output[start..<index]
            start = index + 1
            guard !record.isEmpty else { continue }
            if let newline = record.firstIndex(of: 0x0A) {
                entries.append(HostGitKeyValue(
                    key: String(decoding: record[record.startIndex..<newline], as: UTF8.self),
                    value: String(decoding: record[(newline + 1)...], as: UTF8.self)))
            } else {
                entries.append(HostGitKeyValue(key: String(decoding: record, as: UTF8.self), value: nil))
            }
        }
        return entries
    }

    /// Pure: the read-back check of 3.12.2: `listing` (from `git config --file <tmp> --null --list`) equals `intended`, in
    /// order and byte for byte; a `nil` value matches only `nil`.
    static func readBackMatches(listing: [HostGitKeyValue], intended: [HostGitKeyValue]) -> Bool {
        guard listing.count == intended.count else { return false }
        // Bytes, not `String ==`, which takes canonically equivalent texts as equal.
        for (listed, wanted) in zip(listing, intended) {
            guard Array(listed.key.utf8) == Array(wanted.key.utf8) else { return false }
            switch (listed.value, wanted.value) {
            case (nil, nil):
                continue
            case (let listedValue?, let wantedValue?):
                guard Array(listedValue.utf8) == Array(wantedValue.utf8) else { return false }
            default:
                return false
            }
        }
        return true
    }

    /// Pure: every `<d>` under which `entries` define a `filter.<d>.*` key, minus `lfs` when `lfsDefinedElsewhere`.
    static func requiredFilterNames(_ entries: [HostGitKeyValue], lfsDefinedElsewhere: Bool) -> [String] {
        var seen = Set<[UInt8]>()
        var names: [String] = []
        for entry in entries {
            guard let key = ProfileKey(entry.key), key.section == "filter",
                  let name = key.subsection, !name.isEmpty
            else { continue }
            if lfsDefinedElsewhere && name == "lfs" { continue }
            if seen.insert(Array(name.utf8)).inserted { names.append(name) }
        }
        return names
    }

    /// Section 3.12.2: whether a repository's own `core.excludesFile` or `core.attributesFile`, taken lexically (never
    /// resolved through a link), is copied or makes the staging verbs unavailable. Fifth review, S1: where an agent can
    /// write the repository's config, the value is the agent's, so only a file inside the work tree and the fixed
    /// `<C>/info/exclude` and `<C>/info/attributes` are copied; any other file, the user's own included, is
    /// `stagingUnavailable` here (the builder accepts the user's own value of the key before it asks). A repository whose
    /// config no agent can write keeps the old rule: anything outside every agent-writable root is the user's.
    static func namedFileSource(_ path: String, location: HostGitLocation, trust: HostGitTrustSnapshot)
        -> HostGitNamedFileSource
    {
        // Lexical by bytes (round 6d); a path that cannot be made lexical is not copied.
        guard let file = ProfilePaths.lexical(path), let common = ProfilePaths.lexical(location.commonDirectory),
              let gitDirectory = ProfilePaths.lexical(location.gitDirectory)
        else { return .stagingUnavailable }
        // The two fixed files compared byte for byte (round 6d: `==` on `String` takes the other normal form as equal).
        if HostPathBytes.same(file, ProfilePaths.join(common, "info/exclude"))
            || HostPathBytes.same(file, ProfilePaths.join(common, "info/attributes"))
        {
            return .copy
        }
        // Fix round 6c, G3: a path inside the git directory or the common directory is classified as such BEFORE the work
        // tree is asked. A main checkout's `C` is `<W>/.git`, inside its work tree, so asking the work tree first copied
        // every file of `C` (`config`, anything under `info`).
        if let workTree = location.workTree.flatMap(ProfilePaths.lexical), ProfilePaths.isInside(file, workTree),
           !isInsideAdministrativeDirectory(file, location: location)
        {
            return .copy
        }
        if trust.isInsideAgentWritableRoot(common) || trust.isInsideAgentWritableRoot(gitDirectory) {
            return .stagingUnavailable
        }
        return trust.isInsideAgentWritableRoot(file) ? .stagingUnavailable : .copy
    }

    /// Whether `file` (lexical) lies inside the location's git directory or common directory, by whole components, compared
    /// in a default APFS volume's fold (round 6d: `HostPathBytes.apfsFoldKey`, which also takes `ſ` for `s`, compared by
    /// bytes): on a volume that ignores letter case `<W>/.GIT/config` is `<W>/.git/config`. The fold can only make more
    /// paths count as inside, which refuses more (the two fixed copies are matched byte for byte before this is asked). A
    /// link inside the work tree that leads into `.git` is not seen here; `readCopy` refuses a link anywhere below its base.
    /// A directory that cannot be made lexical counts as holding the file (refuses).
    private static func isInsideAdministrativeDirectory(_ file: String, location: HostGitLocation) -> Bool {
        func folded(_ path: String) -> String { HostPathBytes.apfsFoldKey(path).string ?? path }
        let key = folded(file)
        return [location.gitDirectory, location.commonDirectory].contains { directory in
            guard let lexical = ProfilePaths.lexical(directory) else { return true }
            return ProfilePaths.isInside(key, folded(lexical))
        }
    }

    /// The launch sweep. Removes every entry of `<dataRoot>/host-git` whose name is 16 hex digits and is no recorded
    /// common directory's hash, recursively by `HostGitDescriptorFiles.removeTree` (a link removed as an entry). Never
    /// touches `<dataRoot>/host-git/sdk` or anything below it. Each under `HostGitRepositoryLock.forRepository(hash:)`,
    /// re-checking `HostGitTrust.current` inside the lock; in a folder it keeps, only scratch entries a crash left behind
    /// (older than ten minutes) are removed. A real folder is touched only while its `P/.lock` is held too, tried once
    /// (another app process using it keeps it; one `hostgit.profile.busy` line), and removed with `.lock` last. Then the
    /// old leftovers of `host-git/replay` go. Called once, by `HostGitLaunchRecovery.run`. Returns how many
    /// folders it removed (LOG13 `event=swept`); never throws.
    static func sweepUnrecordedRepositories(dataRoot: URL) async -> Int {
        guard let dataPath = ProfilePaths.lexical(dataRoot.path) else { return 0 }
        let root = ProfilePaths.join(dataPath, "host-git")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        var removed = 0
        // Only 16 lowercase hex digits: `global`, `journal`, `replay`, `index` and `sdk` can never match.
        for name in names.sorted() where ProfilePaths.isRepositoryKey(name) {
            let lock = HostGitRepositoryLock.forRepository(hash: name)
            // A stray entry at the name that is not a real directory (a file, a link) holds no `P/.lock`: it is removed
            // under the in-process lock alone, as before. A real `P` is touched only under `P/.lock` too, tried once: a
            // folder another app process holds is in use there, and is left for the next launch.
            let isFolder: Bool = {
                guard let hostGit = try? ProfileDirectory.open(root) else { return false }
                defer { hostGit.close() }
                return hostGit.entry(name) == .directory
            }()
            let sweepFolder: @Sendable () async -> Bool = { () async -> Bool in
                // Re-read inside the lock: a project recorded since the listing keeps its folder.
                let trust = HostGitTrust.current
                if trust.recordedCommonDirectories.contains(where: {
                    HostGitProfile.repositoryKey(commonDirectory: $0) == name
                }) {
                    // Kept; only its old scratch entries go (delta review 5, N14), under the same lock.
                    if let hostGit = try? ProfileDirectory.open(root) {
                        defer { hostGit.close() }
                        if let repositoryFolder = try? hostGit.child(name) {
                            defer { repositoryFolder.close() }
                            ProfileBuilder.sweepLeftovers(in: repositoryFolder)
                        }
                    }
                    return false
                }
                guard let folder = try? ProfileDirectory.open(root) else { return false }
                defer { folder.close() }
                guard isFolder else {
                    do {
                        try folder.remove(name)
                        return true
                    } catch {
                        return false
                    }
                }
                return HostGitReadRepository.removeRepositoryFolder(name, in: folder)
            }
            let gone: Bool
            if isFolder {
                gone = (try? await lock.withLock(dataRoot: dataRoot, site: "sweep", bound: 0, sweepFolder)) ?? false
            } else {
                gone = await lock.withLock(sweepFolder)
            }
            if gone {
                removed += 1
                ProfileCache.shared.forget(below: ProfilePaths.join(root, name))
            }
        }
        // The replay's crash leftovers (the runner's fix note, 6(c)): shared by every repository, bounded by age only.
        ProfileBuilder.sweepReplayCopies(hostGitRoot: root)
        HostGitNotices.log("hostgit.read.profile repo=- event=swept reason=- dropped=\(removed)", dedupeKey: nil)
        return removed
    }

    /// Removes `P` (`name` in `hostGit`) while its `.lock` is held: every other entry first, then `.lock`, then the
    /// folder itself, which must then be empty. When another process made a new `P/.lock` in between (it waited for the
    /// one just removed), the folder is not empty and stays: that process owns it now. True when `P` is gone.
    private static func removeRepositoryFolder(_ name: String, in hostGit: ProfileDirectory) -> Bool {
        guard let folder = try? hostGit.child(name) else { return false }
        for entry in folder.names() where entry != HostGitRepositoryFileLock.fileName {
            try? folder.remove(entry)
        }
        try? folder.remove(HostGitRepositoryFileLock.fileName)
        folder.close()
        #if os(Windows)
        return (try? hostGit.remove(name)) != nil
        #else
        return unlinkat(hostGit.handle, name, AT_REMOVEDIR) == 0
        #endif
    }

    /// The object format git uses for a profiled call in `profile` (section 3.14; finding SF2 of the fourth H3 review;
    /// added after the declarations were frozen). The index parser must use the id length git will use, and git takes it
    /// from `$GIT_COMMON_DIR/config`, which is `<S>/config` for a profiled call; never the repository's own config (which
    /// the agent can write), and never through an include (git's repository-format read follows none). Synchronous, no
    /// git process: `<S>/config` is read through a descriptor of `S` (`O_NOFOLLOW`, bounded) and parsed strictly as the
    /// builder renders it (`configText`). Nil when the file cannot be read, has a line that rendering never writes, holds
    /// `core.repositoryformatversion` or `extensions.objectformat` twice or without a value, has a version other than 0 or
    /// 1, has an `objectformat` with version 0 (git refuses that repository) or with no version (git ignores the key and
    /// uses SHA-1; refused here, stricter, as no repository git creates looks like that), or names a format git does not
    /// know. A well-formed file without `objectformat` gives `.sha1`.
    static func objectFormat(profile: HostGitReadLocation) -> HostGitObjectFormat? {
        guard let folder = try? HostGitDescriptorFiles.openDirectory(profile.commonDirectory, expected: nil) else {
            return nil
        }
        defer { HostGitDescriptorFiles.close(folder) }
        guard let data = try? HostGitDescriptorFiles.readRegularFile(
            named: "config", in: folder, limit: ProfileFormatText.readLimit)
        else { return nil }
        return ProfileFormatText.objectFormat([UInt8](data))
    }
}

/// `objectFormat(profile:)`'s parser: the two repository-format keys of `<S>/config`, read only in the shape
/// `ProfileText.render` writes (`[section]` or `[section "subsection"]`, then `\t<name> = "<value>"` or `\t<name>`).
private enum ProfileFormatText {
    /// `<S>/config` holds the carried keys of one repository config (1 MiB) and a few of the app's own.
    static let readLimit = 4 << 20

    static func objectFormat(_ bytes: [UInt8]) -> HostGitObjectFormat? {
        var lines = bytes.split(separator: 0x0A, omittingEmptySubsequences: false)
        // Every rendered line ends in a newline: the piece after the last one is empty, and nothing else is.
        guard lines.last?.isEmpty == true else { return nil }
        lines.removeLast()
        var section: [UInt8]?
        var hasSubsection = false
        var version: [UInt8]?
        var format: [UInt8]?
        for line in lines {
            if line.first == 0x5B {
                guard let header = Self.header(line) else { return nil }
                section = header.section
                hasSubsection = header.hasSubsection
                continue
            }
            guard let current = section, let entry = Self.entry(line) else { return nil }
            guard !hasSubsection else { continue }
            if current == Array("core".utf8) && entry.name == Array("repositoryformatversion".utf8) {
                guard version == nil, let value = entry.value else { return nil }
                version = value
            } else if current == Array("extensions".utf8) && entry.name == Array("objectformat".utf8) {
                guard format == nil, let value = entry.value else { return nil }
                format = value
            }
        }
        let isVersionOne: Bool
        if version == nil || version == Array("0".utf8) {
            isVersionOne = false
        } else if version == Array("1".utf8) {
            isVersionOne = true
        } else {
            return nil
        }
        guard let format else { return .sha1 }
        // Version 0: git dies ("repo version is 0, but v1-only extension found"). No version: git ignores the key; the
        // parser refuses rather than guess which reading a later git takes.
        guard isVersionOne else { return nil }
        return HostGitObjectFormat(rawValue: String(decoding: format, as: UTF8.self))
    }

    /// `[section]` or `[section "subsection"]`; the section lowercased as git compares it.
    private static func header(_ line: ArraySlice<UInt8>) -> (section: [UInt8], hasSubsection: Bool)? {
        guard line.count >= 3, line.last == 0x5D else { return nil }
        let inner = line.dropFirst().dropLast()
        guard let space = inner.firstIndex(of: 0x20) else {
            guard isSectionName(inner) else { return nil }
            return (lowercased(inner), false)
        }
        let name = inner[inner.startIndex..<space]
        let quoted = inner[inner.index(after: space)...]
        guard isSectionName(name), quoted.count >= 2, quoted.first == 0x22, quoted.last == 0x22 else { return nil }
        // The subsection: `\` escapes only `\` and `"`, as rendered; an unescaped `"` inside is not rendering's.
        var index = quoted.index(after: quoted.startIndex)
        let end = quoted.index(before: quoted.endIndex)
        while index < end {
            let byte = quoted[index]
            if byte == 0x5C {
                let next = quoted.index(after: index)
                guard next < end, quoted[next] == 0x5C || quoted[next] == 0x22 else { return nil }
                index = quoted.index(after: next)
                continue
            }
            guard byte != 0x22 else { return nil }
            index = quoted.index(after: index)
        }
        return (lowercased(name), true)
    }

    /// `\t<name> = "<value>"` (the value unescaped) or `\t<name>` (no value); the name lowercased.
    private static func entry(_ line: ArraySlice<UInt8>) -> (name: [UInt8], value: [UInt8]?)? {
        guard line.first == 0x09 else { return nil }
        let rest = line.dropFirst()
        guard let space = rest.firstIndex(of: 0x20) else {
            guard isVariableName(rest) else { return nil }
            return (lowercased(rest), nil)
        }
        let name = rest[rest.startIndex..<space]
        let tail = rest[space...]
        guard isVariableName(name), tail.starts(with: Array(" = \"".utf8)), tail.count >= 5, tail.last == 0x22 else {
            return nil
        }
        let body = tail.dropFirst(4).dropLast()
        var value: [UInt8] = []
        var index = body.startIndex
        while index < body.endIndex {
            let byte = body[index]
            index = body.index(after: index)
            if byte == 0x22 { return nil }
            guard byte == 0x5C else {
                value.append(byte)
                continue
            }
            guard index < body.endIndex else { return nil }
            let escaped = body[index]
            index = body.index(after: index)
            switch escaped {
            case 0x5C: value.append(0x5C)
            case 0x22: value.append(0x22)
            case 0x6E: value.append(0x0A)
            case 0x74: value.append(0x09)
            case 0x62: value.append(0x08)
            default: return nil
            }
        }
        return (lowercased(name), value)
    }

    /// git's `iskeychar` for a section: letters, digits and `-`.
    private static func isSectionName(_ bytes: ArraySlice<UInt8>) -> Bool {
        !bytes.isEmpty && bytes.allSatisfy { isLetter($0) || isDigit($0) || $0 == 0x2D }
    }

    /// `[A-Za-z][A-Za-z0-9-]*`.
    private static func isVariableName(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard let first = bytes.first, isLetter(first) else { return false }
        return bytes.allSatisfy { isLetter($0) || isDigit($0) || $0 == 0x2D }
    }

    private static func lowercased(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
        bytes.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }
    }

    private static func isLetter(_ byte: UInt8) -> Bool { (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) }
    private static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
}

/// Section 3.12.2: where a repository's own excludes or attributes file may come from.
enum HostGitNamedFileSource: String, Sendable, Equatable, CaseIterable {
    case copy                                       // inside the work tree, `<C>/info/exclude|attributes`, or (a config
                                                    // no agent can write) outside every agent-writable root
    case stagingUnavailable = "staging-unavailable" // anything else, or not a readable regular file
}

/// The per-`C` actor of 3.12.2. One per repository hash (the 16 hex digits of SHA-256 of the canonical common directory
/// that name `P`), process-wide. An async lock: waiters are served in order; it is not reentrant, so a holder never calls a
/// function that takes it again. Its state is lock-protected; part R1 may declare the conformance `@unchecked Sendable`
/// over private storage.
final class HostGitRepositoryLock: @unchecked Sendable {
    /// One task waiting for the lock (round 6f, integration 5a open item d). `id` names it for its timer; `timer`, when the
    /// wait has a deadline, is cancelled by the release that hands it the lock.
    private struct Waiter {
        let id: UInt64
        let continuation: CheckedContinuation<Bool, Never>
        let timer: Task<Void, Never>?
    }

    /// Guards `held`, `waiters` and `nextWaiterID`; never held across an await.
    private let state = NSLock()
    private var held = false
    private var waiters: [Waiter] = []
    private var nextWaiterID: UInt64 = 0
    /// The hash this instance was made for: the name of `P` its cross-process half locks (`P/.lock`).
    let hash: String

    private init(hash: String) {
        self.hash = hash
    }

    /// `hash` is `HostGitProfile.repositoryKey(commonDirectory:)` (or a folder name the launch sweep found).
    static func forRepository(hash: String) -> HostGitRepositoryLock {
        #if DEBUG
        // Tests only: a second "process" gets its own in-process locks for the same repositories (`P/.lock` is shared,
        // as between two app processes on one data root).
        if let process = testProcess {
            return HostGitRepositoryLockRegistry.shared.instance(for: process + "|" + hash) {
                HostGitRepositoryLock(hash: hash)
            }
        }
        #endif
        return HostGitRepositoryLockRegistry.shared.instance(for: hash) { HostGitRepositoryLock(hash: hash) }
    }

    /// Runs `body` while holding this repository's lock.
    func withLock<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        #if DEBUG
        // Integration round 5a (S-B; supervisor batch 4): the lock is not re-entrant, so a task that asks for it while it
        // holds it waits for ever (a profiled git call started from inside the profile builder did, in an idle process).
        // In a DEBUG build that is a loud failure with a stack instead. The holder is recorded with the holding task, so a
        // child task (which inherits task-local values and may legitimately queue behind its parent) is not taken for it.
        let me = withUnsafeCurrentTask { $0?.hashValue }
        precondition(
            me == nil || Self.heldByTask[ObjectIdentifier(self)] != me,
            "HostGitRepositoryLock \(hash): requested by the task that already holds it (not re-entrant: it would wait for ever)")
        #endif
        _ = await acquire(deadline: nil)
        defer { release() }
        #if DEBUG
        var held = Self.heldByTask
        held[ObjectIdentifier(self)] = me
        return try await Self.$heldByTask.withValue(held) {
            try await body()
        }
        #else
        return try await body()
        #endif
    }

    /// Round 6f (integration 5a open item d; H3-D134): `withLock`, waiting at most until `deadline` (`DispatchTime`
    /// uptime, nanoseconds: the call's one deadline, `HostGitRepositoryFileLock.Context.started` plus its bound). A free
    /// lock is taken whatever the deadline, a deadline already past included. When it was not handed over by the
    /// deadline: `body` is not run, one line `hostgit.profile.busy … site=in-process` is written, and
    /// `HostGitProfileFailure.repositoryBusy` (M26) is thrown. The waiter that gives up leaves the lock as it found it:
    /// it held nothing, and it is gone from the queue before anyone could hand it the lock (see `acquire`). The DEBUG
    /// re-entry check is `withLock(_:)`'s.
    func withLock<T: Sendable>(until deadline: UInt64, _ body: @Sendable () async throws -> T) async throws -> T {
        #if DEBUG
        let me = withUnsafeCurrentTask { $0?.hashValue }
        precondition(
            me == nil || Self.heldByTask[ObjectIdentifier(self)] != me,
            "HostGitRepositoryLock \(hash): requested by the task that already holds it (not re-entrant: it would wait for ever)")
        #endif
        let asked = DispatchTime.now().uptimeNanoseconds
        guard await acquire(deadline: deadline) else {
            let waited = DispatchTime.now().uptimeNanoseconds &- asked
            let logged = ProfilePaths.isRepositoryKey(hash) ? String(hash.prefix(8)) : "-"
            HostGitNotices.log(
                "hostgit.profile.busy repo=\(logged) site=in-process waitedMs=\(waited / 1_000_000)", dedupeKey: nil)
            throw HostGitProfileFailure.repositoryBusy
        }
        defer { release() }
        #if DEBUG
        var held = Self.heldByTask
        held[ObjectIdentifier(self)] = me
        return try await Self.$heldByTask.withValue(held) {
            try await body()
        }
        #else
        return try await body()
        #endif
    }

    #if DEBUG
    /// Integration round 5a: the in-process locks held in the current task's context, each with the task that holds it
    /// (DEBUG only; see `withLock`).
    @TaskLocal static var heldByTask: [ObjectIdentifier: Int] = [:]

    /// Tests only (integration round 5a, supervisor batch 7): when set, a profiled call's request for a repository's lock
    /// from the task that already holds it (`HostGitReadRepository.readLocation`, the entry a git call made from inside
    /// the profile builder takes) calls this with the repository's hash and fails as `buildFailed`, instead of stopping at
    /// `withLock`'s `precondition`; unset, nothing changes. Release: compiled out (with `isHeldByCurrentTask`).
    @TaskLocal static var testReentryHook: (@Sendable (String) -> Void)?

    /// `withLock`'s re-entry condition: the current task holds this lock.
    var isHeldByCurrentTask: Bool {
        let me = withUnsafeCurrentTask { $0?.hashValue }
        return me != nil && Self.heldByTask[ObjectIdentifier(self)] == me
    }
    #endif

    /// True when the lock was taken; false only when `deadline` passed first (nil: no deadline, never false). Waiting
    /// cannot throw and is not cancelled: a cancelled waiter still takes its turn, so the order holds.
    ///
    /// Round 6f (integration 5a open item d): who resumes each continuation, once. A waiter's continuation is resumed by
    /// whoever REMOVES its entry from `waiters`, and an entry is removed only under `state`, so by exactly one of two:
    /// - `release()`, which removes the FIRST entry and resumes it with `true` (the lock stays held: handed over), after
    ///   cancelling its timer;
    /// - the waiter's own timer (a deadline only), which at the deadline removes the entry with ITS id, if it is still
    ///   there, and resumes it with `false`. If `release()` removed it first, the timer finds no entry and resumes nothing.
    /// A waiter that gave up held nothing and is no longer queued, so `held` and the queue are as if it had never asked:
    /// the next `release()` hands the lock to the next waiter or frees it (no lost wake-up, no leaked hold).
    private func acquire(deadline: UInt64?) async -> Bool {
        #if DEBUG
        let onWait = Self.testOnWait
        #endif
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let now: Bool = state.withLock {
                if !held {
                    held = true
                    return true
                }
                nextWaiterID &+= 1
                let id = nextWaiterID
                // Made under `state`, so the entry holds its timer before any `release()` can see the entry. The timer's
                // body takes `state` only after it is scheduled, never while this closure holds it.
                let timer: Task<Void, Never>? = deadline.map { deadline in
                    Task { [self] in await self.expire(waiter: id, at: deadline) }
                }
                waiters.append(Waiter(id: id, continuation: continuation, timer: timer))
                return false
            }
            if now {
                continuation.resume(returning: true)
            } else {
                #if DEBUG
                onWait?(hash)
                #endif
            }
        }
    }

    /// A waiter's timer: sleeps until `deadline` (or until `release()` cancels it on handing that waiter the lock), then
    /// removes the waiter's entry if it is still queued and resumes it with `false`.
    private func expire(waiter id: UInt64, at deadline: UInt64) async {
        let now = DispatchTime.now().uptimeNanoseconds
        if deadline > now {
            try? await Task.sleep(nanoseconds: deadline - now)
        }
        #if DEBUG
        // Tests only (round 6g, review RC, RC-T3): the moment between the sleep and taking `state`, where a release can
        // hand this very waiter the lock first.
        if let hook = Self.testBeforeExpireTakesState { await hook() }
        #endif
        let expired: CheckedContinuation<Bool, Never>? = state.withLock {
            guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
            // Cancelled early by `release()`: the entry is already gone, so this branch is never reached for it. A sleep
            // that ended early for another reason (it cannot: nothing else cancels this task) would only end the wait
            // sooner, never hand out the lock.
            return waiters.remove(at: index).continuation
        }
        expired?.resume(returning: false)
    }

    /// Whether some task holds this in-process lock (the order rule's check: `takeFileLock` is for its holder only).
    var isHeld: Bool { state.withLock { held } }

    #if DEBUG
    /// Tests only: a name standing for another app process (its own in-process lock registry; see `forRepository`).
    @TaskLocal static var testProcess: String?
    /// Tests only: called (with the hash) when `withLock` has to wait for another holder of this in-process lock.
    @TaskLocal static var testOnWait: (@Sendable (String) -> Void)?
    /// Tests only (round 6g, review RC, RC-T3): awaited by a waiter's timer (`expire`) after its sleep and before it
    /// takes `state`. The timer task is created inside `acquire`, so it inherits the value the waiting task had bound.
    @TaskLocal static var testBeforeExpireTakesState: (@Sendable () async -> Void)?
    #endif

    /// Hands the lock to the first waiter (it stays held), or frees it. A waiter whose deadline passed is no longer in
    /// `waiters` (its timer removed it under `state`), so it is never handed the lock.
    private func release() {
        let next: Waiter? = state.withLock {
            guard !waiters.isEmpty else {
                held = false
                return nil
            }
            return waiters.removeFirst()
        }
        guard let next else { return }
        next.timer?.cancel()
        next.continuation.resume(returning: true)
    }

    #if DEBUG
    /// Tests only (round 6f): the number of queued waiters, to tell a timed-out waiter gone from the queue.
    var testWaiterCount: Int { state.withLock { waiters.count } }
    #endif
}

// MARK: - Private: the lock registry

/// One `HostGitRepositoryLock` per hash for the life of the process (a few bytes per repository).
private final class HostGitRepositoryLockRegistry: @unchecked Sendable {
    static let shared = HostGitRepositoryLockRegistry()
    private let guardLock = NSLock()
    private var locks: [String: HostGitRepositoryLock] = [:]

    func instance(for hash: String, make: () -> HostGitRepositoryLock) -> HostGitRepositoryLock {
        guardLock.withLock {
            if let existing = locks[hash] { return existing }
            let created = make()
            locks[hash] = created
            return created
        }
    }
}

// MARK: - The cross-process half of the repository lock (delta review 5, N4; review 5, N13)

/// `HostGitRepositoryLock` holds within one process only, but on a Mac the release, canary and dev builds share one data
/// root (`NucleicPaths.dataRoot`) and may run at once on the same project. The second half is a `flock` on `P/.lock`
/// (`P` = `<dataRoot>/host-git/<hash>`). The rules:
/// - Order: always taken by a task that already holds the same repository's in-process lock, and released before it.
///   `takeFileLock` refuses a caller when the in-process lock is not held at all.
/// - Holders, each for the span named:
///   - the builder's slow path, from the decision to build or refresh to its last write (the fast path takes none: it
///     only compares bytes, and every write of `S` lands by rename);
///   - a config-writing call, from before its before-listing to its replay applied or journaled;
///   - the completion of a pending replay;
///   - the launch sweep and launch recovery, for each `P` they touch.
/// - Bound (round 6d, item 6; delta review 7 F6): ONE deadline per call, `fileLockWaitBound` (or the caller's bound)
///   from the moment the call starts to wait, before the in-process lock. The in-process wait is not cut short (its
///   holders are this process's own calls, each bounded itself), but it counts: the wait for `P/.lock` gets only what is
///   left of the deadline, and a call whose deadline passed while it waited in-process tries `P/.lock` once. Before,
///   the bound restarted for each waiter, so N calls queued behind a holder that waited for another process waited up to
///   N times the bound. At the deadline the caller fails with `HostGitProfileFailure.repositoryBusy` (M26: another copy
///   of Nucleic is working in this repository; was `buildFailed`, "the copy couldn't be written") and one line,
///   `hostgit.profile.busy`. That happens, for example, while another process holds it for a long journaled
///   `worktree add` checkout. A `P/.lock` that cannot be used at all (a link, not a regular file) stays `buildFailed`.
/// - A process that dies releases it: the kernel drops a `flock` when the last descriptor of its open file description
///   closes. The descriptor is `O_CLOEXEC`, so no git child inherits it.
extension HostGitRepositoryLock {
    /// How long a holder of the in-process lock waits for `P/.lock`. It covers every honest config-writing call of
    /// another process except a long checkout (`worktree add`, `checkout`, `switch` of a large tree), whose wait then
    /// ends in the profile-unavailable refusal instead of a hang of up to the runner's ten-minute limit.
    static let fileLockWaitBound: TimeInterval = 120

    /// Runs `body` holding this repository's in-process lock and then `P/.lock`. Both are released in reverse order. One
    /// deadline (round 6d, item 6): `bound` (default `fileLockWaitBound`; 0 tries once) counted from before the in-process
    /// wait. Throws, with `body` not run, `HostGitProfileFailure.repositoryBusy` when `P/.lock` was not taken by the
    /// deadline (another process holds it), and `buildFailed` when it cannot be used (a link, not a regular file).
    func withLock<T: Sendable>(
        dataRoot: URL, site: String, bound: TimeInterval? = nil, _ body: @Sendable () async throws -> T
    ) async throws -> T {
        // Taken before the in-process wait, so that wait counts against the deadline.
        let context = HostGitRepositoryFileLock.Context.current
        // Round 6f (integration 5a open item d; H3-D134): the in-process wait ends at the call's one deadline too (its
        // context's bound, or the caller's when that is longer: a `bound: 0` launch or sweep caller still waits for this
        // process's own holders up to `fileLockWaitBound`, as it did with no bound at all, and then tries `P/.lock` once).
        // Not handed the lock by then throws `repositoryBusy`, with `body` not run.
        return try await withLock(until: context.oneDeadline(atLeast: bound)) { () async throws -> T in
            switch await self.takeFileLockOutcome(dataRoot: dataRoot, site: site, bound: bound, context: context) {
            case .taken(let file):
                defer { file.release() }
                return try await body()
            case .busy:
                throw HostGitProfileFailure.repositoryBusy
            case .refused:
                throw HostGitProfileFailure.buildFailed
            }
        }
    }

    /// `P/.lock` for the holder of this in-process lock (never before it; nil at once when nobody holds it). Nil when it
    /// was not taken by the deadline or cannot be used; each nil writes one line. `context` carries the bound, the moment
    /// the call started to wait (round 6d: the one deadline is `started + bound`) and the test hooks into a detached task
    /// (the runner's held lock), which does not inherit task-local values; a caller that takes it before its in-process
    /// wait has that wait counted. Without one, the deadline starts now.
    func takeFileLock(
        dataRoot: URL, site: String, bound: TimeInterval? = nil, context: HostGitRepositoryFileLock.Context? = nil
    ) async -> HostGitRepositoryFileLock? {
        guard case .taken(let file) = await takeFileLockOutcome(
            dataRoot: dataRoot, site: site, bound: bound, context: context)
        else { return nil }
        return file
    }

    /// What `takeFileLock` gave, with "not taken by the deadline" (`busy`) told apart from "cannot be used" (`refused`)
    /// (round 6d, item 6: `repositoryBusy` vs `buildFailed`).
    enum FileLockOutcome: Sendable {
        case taken(HostGitRepositoryFileLock)
        case busy
        case refused
    }

    /// `takeFileLock`, with its outcome.
    func takeFileLockOutcome(
        dataRoot: URL, site: String, bound: TimeInterval? = nil, context: HostGitRepositoryFileLock.Context? = nil
    ) async -> FileLockOutcome {
        guard isHeld else {
            HostGitRepositoryFileLock.logRefused(hash: hash, site: site, reason: "order")
            return .refused
        }
        let context = context ?? .current
        return await HostGitRepositoryFileLock.acquireOutcome(
            hash: hash, dataRoot: dataRoot, site: site, bound: bound ?? context.bound, context: context)
    }

    /// The completion of a journaled call's pending replay (3.12.4, H3-D105), as the runner and the staging wrapper run it
    /// before they build or read the profile. Under both locks, it re-reads the journal and runs
    /// `HostGitLaunchRecovery.completePendingReplay`. Returns LOG18's `replay=` value, or nil when nothing was pending
    /// any more (another process completed it). Throws what `withLock` throws (round 6e, review A1 S5-2/S3-6: this said
    /// `buildFailed`): `HostGitProfileFailure.repositoryBusy` when `P/.lock` was not taken by its deadline,
    /// `buildFailed` when it cannot be used (a link, not a regular file); the entry then stays pending. Callers pass the
    /// failure through as it is (`GitRunner.lockFailure`, the index guard's `readProfile`).
    static func completePendingReplay(
        location: HostGitLocation, identity: HostGitLocationIdentity, dataRoot: URL,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async throws -> String? {
        let key = HostGitProfile.repositoryKey(commonDirectory: location.commonDirectory)
        return try await forRepository(hash: key).withLock(dataRoot: dataRoot, site: "replay") { () async -> String? in
            guard HostGitReplayJournal.pending(commonDirectory: location.commonDirectory, dataRoot: dataRoot) != nil else {
                return nil
            }
            return await HostGitLaunchRecovery.completePendingReplay(
                location: location, identity: identity, dataRoot: dataRoot, probe: probe)
        }
    }
}

/// One holding of `P/.lock`: a descriptor with an exclusive `flock` on it. `release()` is idempotent; dropping the last
/// reference releases too.
final class HostGitRepositoryFileLock: @unchecked Sendable {
    /// What a wait uses, taken from the task that asks (task-local values do not reach a detached task).
    struct Context: Sendable {
        var bound: TimeInterval
        /// Round 6d (item 6): when the call started to wait (`DispatchTime` uptime, nanoseconds). The one deadline of the
        /// call is this plus the bound in use; `current` sets it to now, so a caller that takes the context before its
        /// in-process wait has that wait counted.
        var started: UInt64 = DispatchTime.now().uptimeNanoseconds
        #if DEBUG
        var onContention: (@Sendable (String) -> Void)?
        #endif

        static var current: Context {
            #if DEBUG
            return Context(
                bound: HostGitRepositoryFileLock.testWaitBound ?? HostGitRepositoryLock.fileLockWaitBound,
                onContention: HostGitRepositoryFileLock.testOnContention)
            #else
            return Context(bound: HostGitRepositoryLock.fileLockWaitBound)
            #endif
        }

        /// Round 6f (H3-D134): the call's one deadline, `started + bound` (`DispatchTime` uptime, nanoseconds), the bound
        /// clamped to a day as `acquireOutcome` clamps it.
        var deadline: UInt64 { oneDeadline(atLeast: nil) }

        /// `deadline`, with `bound` in place of the context's own when `bound` is longer.
        func oneDeadline(atLeast bound: TimeInterval?) -> UInt64 {
            let seconds = max(0, min(max(self.bound, bound ?? 0), 86_400))
            return started &+ UInt64(seconds * 1_000_000_000)
        }
    }

    /// The lock file's name in `P`. Every lister of `P` leaves it alone; removing `P` removes it with the folder.
    static let fileName = ".lock"

    private let state = NSLock()
    private var descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        release()
    }

    func release() {
        let taken: Int32 = state.withLock {
            let current = descriptor
            descriptor = -1
            return current
        }
        guard taken >= 0 else { return }
        #if !os(Windows)
        _ = flock(taken, LOCK_UN)
        #endif
        HostGitDescriptorFiles.close(taken)
    }

    #if DEBUG
    /// Tests only: a short bound in place of `HostGitRepositoryLock.fileLockWaitBound`.
    @TaskLocal static var testWaitBound: TimeInterval?
    /// Tests only: called (with the hash) the first time a wait finds `P/.lock` held by another holder.
    @TaskLocal static var testOnContention: (@Sendable (String) -> Void)?
    #endif

    /// Polls `flock(LOCK_EX | LOCK_NB)` with a growing pause (5 ms to 250 ms), never blocking a thread. The pause is not
    /// cancellable, as the in-process wait is not. Windows: no file lock (the in-process lock only). Round 6d (item 6): the
    /// wait ends at the call's one deadline, `context.started + bound`; a deadline already past (the in-process wait used
    /// it up) still tries once. `busy` when not taken by then, `refused` when it cannot be used.
    static func acquireOutcome(
        hash: String, dataRoot: URL, site: String, bound: TimeInterval, context: Context
    ) async -> HostGitRepositoryLock.FileLockOutcome {
        #if os(Windows)
        return .taken(HostGitRepositoryFileLock(descriptor: -1))
        #else
        let started = context.started
        let limit = UInt64(max(0, min(bound, 86_400)) * 1_000_000_000)
        var pauseNanoseconds: UInt64 = 5_000_000
        var contended = false
        while true {
            switch attempt(hash: hash, dataRoot: dataRoot) {
            case .taken(let taken):
                return .taken(HostGitRepositoryFileLock(descriptor: taken))
            case .refused(let reason):
                logRefused(hash: hash, site: site, reason: reason)
                return .refused
            case .busy:
                if !contended {
                    contended = true
                    #if DEBUG
                    context.onContention?(hash)
                    #endif
                }
            case .moved:
                break
            }
            let waited = DispatchTime.now().uptimeNanoseconds &- started
            guard waited < limit else {
                HostGitNotices.log(
                    "hostgit.profile.busy repo=\(logHash(hash)) site=\(site) waitedMs=\(waited / 1_000_000)",
                    dedupeKey: nil)
                return .busy
            }
            await pause(nanoseconds: min(pauseNanoseconds, limit - waited))
            pauseNanoseconds = min(pauseNanoseconds * 2, 250_000_000)
        }
        #endif
    }

    /// `hostgit.profile.lock`: `P/.lock` could not be used at all (`link`, `not-file`, `open`, `flock`, `name`, `order`).
    static func logRefused(hash: String, site: String, reason: String) {
        HostGitNotices.log(
            "hostgit.profile.lock repo=\(logHash(hash)) site=\(site) reason=\(reason)", dedupeKey: nil)
    }

    /// The 8-digit hash of the log lines: the first 8 of the 16 digits (the same SHA-256).
    private static func logHash(_ hash: String) -> String {
        ProfilePaths.isRepositoryKey(hash) ? String(hash.prefix(8)) : "-"
    }

    private enum Attempt {
        case taken(Int32)
        case busy
        /// Locked, but `P` or its `.lock` is no longer the one at the name (a launch sweep elsewhere removed `P`).
        case moved
        case refused(String)
    }

    #if !os(Windows)
    /// One try. `<dataRoot>/host-git` and `P` are made 0700 when absent, as the builder makes them. `.lock` is opened
    /// relative to `P`'s descriptor with `O_CREAT | O_NOFOLLOW | O_NONBLOCK` (mode 0600 when new). A link is refused
    /// (`ELOOP`), never followed. A FIFO or anything else that is not a regular file is refused. After the `flock`, the
    /// file must still be `P/.lock`, and `P` still `host-git/<hash>`.
    private static func attempt(hash: String, dataRoot: URL) -> Attempt {
        guard ProfilePaths.isRepositoryKey(hash), let dataPath = ProfilePaths.lexical(dataRoot.path) else {
            return .refused("name")
        }
        let hostGitRoot = ProfilePaths.join(dataPath, "host-git")
        if !FileManager.default.fileExists(atPath: dataPath) {
            try? FileManager.default.createDirectory(atPath: dataPath, withIntermediateDirectories: true)
        }
        if mkdir(hostGitRoot, 0o700) != 0 && errno != EEXIST { return .refused("open") }
        guard let root = try? ProfileDirectory.open(hostGitRoot) else { return .refused("open") }
        defer { root.close() }
        guard let folder = try? root.childCreating(hash) else { return .refused("open") }
        defer { folder.close() }
        var opened: Int32
        repeat {
            opened = openat(
                folder.handle, fileName, O_RDONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_NOCTTY,
                mode_t(0o600))
        } while opened < 0 && errno == EINTR
        guard opened >= 0 else { return .refused(errno == ELOOP ? "link" : "open") }
        var info = stat()
        guard fstat(opened, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            HostGitDescriptorFiles.close(opened)
            return .refused("not-file")
        }
        var result: Int32
        repeat {
            result = flock(opened, LOCK_EX | LOCK_NB)
        } while result != 0 && errno == EINTR
        if result != 0 {
            let code = errno
            HostGitDescriptorFiles.close(opened)
            return (code == EWOULDBLOCK || code == EAGAIN) ? .busy : .refused("flock")
        }
        var named = stat()
        var folderNamed = stat()
        var folderOpen = stat()
        guard fstatat(folder.handle, fileName, &named, AT_SYMLINK_NOFOLLOW) == 0,
              SessionFileOpen.Identity(named) == SessionFileOpen.Identity(info),
              fstatat(root.handle, hash, &folderNamed, AT_SYMLINK_NOFOLLOW) == 0,
              fstat(folder.handle, &folderOpen) == 0,
              SessionFileOpen.Identity(folderNamed) == SessionFileOpen.Identity(folderOpen)
        else {
            HostGitDescriptorFiles.close(opened)
            return .moved
        }
        return .taken(opened)
    }

    private static func pause(nanoseconds: UInt64) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(Int(nanoseconds))) {
                continuation.resume()
            }
        }
    }
    #endif
}

// MARK: - Private: keys, the program-key guard and the text

/// A key as `git config --null --list` prints it: the section before the first dot, the name after the last, the
/// subsection between (dotted or empty allowed). Section and name lowercased; the subsection as written.
private struct ProfileKey {
    let section: String
    let subsection: String?
    let name: String

    init?(_ key: String) {
        // Split on bytes: a combining mark after a dot would hide the dot from `Character` comparison.
        let bytes = Array(key.utf8)
        guard let first = bytes.firstIndex(of: 0x2E), let last = bytes.lastIndex(of: 0x2E) else { return nil }
        section = String(decoding: bytes[..<first], as: UTF8.self).lowercased()
        name = String(decoding: bytes[(last + 1)...], as: UTF8.self).lowercased()
        subsection = first == last ? nil : String(decoding: bytes[(first + 1)..<last], as: UTF8.self)
    }

    /// The key as git prints it.
    var normalized: String {
        if let subsection { return "\(section).\(subsection).\(name)" }
        return "\(section).\(name)"
    }

    var lowercasedSubsection: String? { subsection?.lowercased() }
}

/// The guarantee against program keys, independent of `HostGitProfileKeys` (whatever its lists say): no entry the builder
/// passes as carried may name a program, a hook, a filter or driver command, an editor, a pager, a helper or a transport,
/// nor be one of the profile's structural keys. Exempt entries must be the ten keys of 3.6.6, driver entries the user's own
/// `filter.<d>.*` and `merge.<d>.*` definitions (H3-D62), and the LFS entries `filter.lfs.*` (3.6.5). Every text function
/// checks its entries here and throws `unwritableEntry` otherwise.
private enum ProfileKeyGuard {
    private static let wholeSections: Set<String> = [
        "alias", "browser", "bundle", "difftool", "filter", "fsmonitor", "gpg", "guitool", "hook", "imap", "include",
        "includeif", "instaweb", "man", "mergetool", "pager", "promisor", "receive", "sendemail", "sequence", "trailer",
        "uploadpack",
    ]
    private static let coreNames: Set<String> = [
        "alternaterefscommand", "askpass", "bare", "editor", "fsmonitor", "fsmonitorhookversion", "gitproxy", "hookspath",
        "pager", "sshcommand", "worktree",
    ]
    /// Section 3.12.2's repository-format extensions, the only `extensions.*` names a profile file may hold.
    static let carriedExtensions: Set<String> = [
        "objectformat", "compatobjectformat", "refstorage", "partialclone", "preciousobjects", "relativeworktrees", "noop",
    ]

    /// True for a key no carried entry may be.
    static func refusedAsCarried(_ key: ProfileKey, fromRepository: Bool) -> Bool {
        if wholeSections.contains(key.section) { return true }
        let name = key.name
        let hasSubsection = key.subsection != nil
        switch key.section {
        case "core":
            return !hasSubsection && coreNames.contains(name)
        case "diff":
            return hasSubsection
                ? (name == "textconv" || name == "command") : ["external", "tool", "guitool", "orderfile"].contains(name)
        case "merge":
            return hasSubsection ? name == "driver" : ["tool", "guitool", "autostash"].contains(name)
        case "credential":
            return name == "helper"
        case "remote":
            return hasSubsection && ["uploadpack", "receivepack", "vcs", "proxy", "proxyauthmethod"].contains(name)
        case "submodule":
            return hasSubsection && name == "update"
        case "pull":
            return name == "twohead" || name == "octopus" || name == "autostash"
        case "branch":
            return hasSubsection && name == "mergeoptions"
        case "lfs":
            if name == "standalonetransferagent" { return true }
            guard let sub = key.lowercasedSubsection else { return false }
            // By bytes (round 6d, item 12): `hasPrefix("extension.")` compares clusters, so a subsection
            // `extension.\u{301}x` (the dot merged with the mark) did not match and its `clean` program was carried.
            return sub == "extension" || sub.utf8.starts(with: "extension.".utf8) || sub == "customtransfer"
                || sub.utf8.starts(with: "customtransfer.".utf8)
        case "gc":
            return name == "recentobjectshook"
        case "interactive":
            return name == "difffilter"
        case "ssh":
            return name == "variant"
        case "web":
            return name == "browser"
        case "commit":
            return name == "gpgsign" || name == "template"
        case "tag", "push":
            return name == "gpgsign"
        case "user":
            return name == "signingkey"
        case "extensions":
            // Only the extensions 3.12.2 carries, never with a subsection: `worktreeConfig` would make git read the admin
            // directory's own `config.worktree` (fifth review, S2), and any other changes how git reads the repository.
            return hasSubsection || !carriedExtensions.contains(name)
        case "worktree":
            return name == "userelativepaths"
        case "protocol":
            return name == "allow"
        case "fetch":
            // `fetch.fsck.skipList` names a file git dies on and prints a line of (fifth review, N2).
            return name == "bundleuri" || (key.lowercasedSubsection == "fsck" && name == "skiplist")
        case "transfer":
            return name == "bundleuri"
        case "init":
            return name == "templatedir"   // a directory whose `hooks/` `init` and `clone` copy (N2)
        case "mailmap":
            return name == "file"
        case "blame":
            return name == "ignorerevsfile"
        case "fsck":
            return name == "skiplist"
        case "index":
            // Fourth review, SF1: a thread count above 1 makes git read the index at offsets the checked copy does not
            // cover; the two `record` switches decide whether git writes those offsets.
            return ["threads", "recordoffsettable", "recordendofindexentries"].contains(name)
        case "rebase":
            // Fifth review, M1: an autostash starts `stash` children whose status runs git inside a populated submodule.
            return name == "autostash"
        case "http":
            // The repository's own network keys (chain 14) never reach `S/config`; the user's do reach `S/global`.
            return fromRepository
        default:
            return false
        }
    }

    /// True for a value no entry of `key` may hold in a profile file, whatever the key's name allows (delta review 5,
    /// MF2). git (2.56.1, `setup.c` `handle_extension` and `parse_reference_uri`) takes an `extensions.refStorage` of
    /// the form `<format>://<payload>` as a place to keep every ref and reflog, so only the two plain format names are
    /// written, compared byte for byte as git's `strcmp` compares them. git runs `fetch <name> …` for each promisor remote
    /// (`promisor-remote.c` `fetch_objects`), the name positional, so a name starting with `-` is an option of that fetch
    /// (`--upload-pack=<program>`, V on 2.47.3): `extensions.partialClone` must name something, and no promisor remote
    /// (`remote.<name>.promisor`, `remote.<name>.partialCloneFilter`) may start with `-`.
    static func refusedValue(_ key: ProfileKey, value: String?) -> Bool {
        switch key.section {
        case "extensions" where key.subsection == nil && key.name == "refstorage":
            return !isPlainRefFormat(value)
        case "extensions" where key.subsection == nil && key.name == "partialclone":
            guard let value else { return true }
            return value.utf8.first == UInt8(ascii: "-")
        case "remote":
            guard let remote = key.subsection, key.name == "promisor" || key.name == "partialclonefilter" else {
                return false
            }
            return remote.utf8.first == UInt8(ascii: "-")
        default:
            return false
        }
    }

    /// `files` or `reftable` exactly: the names `ref_storage_format_by_name` knows, with no payload.
    static func isPlainRefFormat(_ value: String?) -> Bool {
        guard let value else { return false }
        let bytes = Array(value.utf8)
        return bytes == Array("files".utf8) || bytes == Array("reftable".utf8)
    }

    /// `files` exactly (round 6d, item 1): the one ref format carried for a location inside an agent-writable root.
    static func isFilesRefFormat(_ value: String?) -> Bool {
        guard let value else { return false }
        return Array(value.utf8) == Array("files".utf8)
    }

    /// The keys of 3.6.6 (owner answer e7), and round 6d's `http.*` family (honest-use review H2-6): for a location no
    /// agent can write, the repository's own network settings (`http.<name>` and `http.<url>.<name>`, every name: a proxy,
    /// a CA, a client certificate or key, an extra header) are carried as git would read them. No `http.*` key names a
    /// program; the ones that name a file name the user's own file there. Every other location keeps today's rule
    /// (`HostGitProfileKeys.userFilesOnly`: from the user's files only).
    static func isExemptKey(_ key: ProfileKey) -> Bool {
        let name = key.name
        switch key.section {
        case "http":
            return !name.isEmpty
        case "core":
            return key.subsection == nil && name == "sshcommand"
        case "credential":
            return name == "helper"
        case "gpg":
            if key.subsection == nil { return name == "program" || name == "format" }
            if name == "program" { return true }
            return key.lowercasedSubsection == "ssh" && name == "defaultkeycommand"
        case "user":
            return key.subsection == nil && name == "signingkey"
        case "commit", "tag":
            return key.subsection == nil && name == "gpgsign"
        case "remote":
            // Round 6e (review A1, S3-9): an exempt repository's own per-remote proxy, as plain git reads it (beside the
            // `http.proxy` of round 6d's `http` rule); `HostGitProfileKeys.exemptOnly` names the same two keys.
            // Round 6f (review RC, RC-2 (b); H3-D132): its own push URL too; `HostGitProfileKeys.exemptOnly` names it.
            // Round 6g (review RC, RC6f-6; H3-D145): and its own LFS push URL (`remote.<n>.lfspushurl`), the same rule.
            return key.subsection != nil
                && (name == "proxy" || name == "proxyauthmethod" || name == "pushurl" || name == "lfspushurl")
        case "lfs":
            // Round 6g (RC6f-6; H3-D145): an exempt repository's own `lfs.pushurl` (no subsection); for every other
            // location it comes from the user's files only (`HostGitProfileKeys.userFilesOnly`).
            return key.subsection == nil && name == "pushurl"
        case "url":
            // Round 6f (RC-2 (b)): an exempt repository's own URL rewrites (`url.<base>.insteadOf` and `pushInsteadOf`);
            // for every other location they come from the user's files only.
            return key.subsection != nil && (name == "insteadof" || name == "pushinsteadof")
        default:
            return false
        }
    }

    /// The user's own driver definitions (H3-D62): `filter.<d>.{clean,smudge,process,required}` and
    /// `merge.<d>.{driver,name,recursive}`.
    static func isDriverDefinition(_ key: ProfileKey) -> Bool {
        guard let sub = key.subsection, !sub.isEmpty else { return false }
        switch key.section {
        case "filter": return ["clean", "smudge", "process", "required"].contains(key.name)
        case "merge": return ["driver", "name", "recursive"].contains(key.name)
        default: return false
        }
    }

    static func isLFSFilter(_ key: ProfileKey) -> Bool {
        key.section == "filter" && key.subsection == "lfs" && ["clean", "smudge", "process", "required"].contains(key.name)
    }
}

/// The entries each profile file holds, checked, and their text (3.12.2, H3-D74, H3-D88).
private enum ProfileText {
    static func configEntries(
        carried: [HostGitKeyValue], exemptEntries: [HostGitKeyValue], isBare: Bool, includesWorktreeKeys: Bool
    ) throws -> [HostGitKeyValue] {
        var entries = [HostGitKeyValue(key: "core.bare", value: isBare ? "true" : "false")]
        entries += try checked(carried, { !ProfileKeyGuard.refusedAsCarried($0, fromRepository: true) })
        entries += try checked(exemptEntries, { ProfileKeyGuard.isExemptKey($0) })
        if includesWorktreeKeys {
            entries.append(HostGitKeyValue(key: "include.path", value: HostGitReadRepository.worktreeKeysFileName))
        }
        return entries
    }

    static func worktreeEntries(_ carried: [HostGitKeyValue]) throws -> [HostGitKeyValue] {
        try checked(carried, { !ProfileKeyGuard.refusedAsCarried($0, fromRepository: true) })
    }

    static func globalEntries(
        carried: [HostGitKeyValue], userDrivers: [HostGitKeyValue], lfsFilter: [HostGitKeyValue],
        exemptEntries: [HostGitKeyValue]
    ) throws -> [HostGitKeyValue] {
        var entries = try checked(carried, { !ProfileKeyGuard.refusedAsCarried($0, fromRepository: false) })
        entries += try checked(userDrivers, { ProfileKeyGuard.isDriverDefinition($0) })
        entries += try checked(lfsFilter, { ProfileKeyGuard.isLFSFilter($0) })
        entries += try checked(exemptEntries, { ProfileKeyGuard.isExemptKey($0) })
        return entries
    }

    /// Each entry with its key normalized as git lists it; throws when `allowed` refuses one, the key is malformed, or the
    /// value is one no profile file may hold (`ProfileKeyGuard.refusedValue`, in every slot).
    private static func checked(_ entries: [HostGitKeyValue], _ allowed: (ProfileKey) -> Bool) throws -> [HostGitKeyValue] {
        var result: [HostGitKeyValue] = []
        for entry in entries {
            guard let key = ProfileKey(entry.key), allowed(key), !ProfileKeyGuard.refusedValue(key, value: entry.value)
            else { throw HostGitProfileFailure.unwritableEntry }
            result.append(HostGitKeyValue(key: key.normalized, value: entry.value))
        }
        return result
    }

    /// One section header per entry, then `\t<name> = "<value>"`, or a bare `\t<name>` for a valueless entry.
    static func render(_ entries: [HostGitKeyValue]) throws -> String {
        var text = ""
        for entry in entries {
            guard let key = ProfileKey(entry.key), isSectionName(key.section), isVariableName(key.name) else {
                throw HostGitProfileFailure.unwritableEntry
            }
            if let subsection = key.subsection {
                guard !subsection.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\u{0}" }) else {
                    throw HostGitProfileFailure.unwritableEntry
                }
                var escaped = ""
                for scalar in subsection.unicodeScalars {
                    if scalar == "\\" || scalar == "\"" { escaped += "\\" }
                    escaped.unicodeScalars.append(scalar)
                }
                text += "[\(key.section) \"\(escaped)\"]\n"
            } else {
                text += "[\(key.section)]\n"
            }
            if let value = entry.value {
                guard let quoted = HostGitReadRepository.quotedValue(value) else {
                    throw HostGitProfileFailure.unwritableEntry
                }
                text += "\t\(key.name) = \(quoted)\n"
            } else {
                text += "\t\(key.name)\n"
            }
        }
        return text
    }

    /// git's `iskeychar` for a section: letters, digits and `-`.
    private static func isSectionName(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { isLetter($0) || isDigit($0) || $0 == 0x2D }
    }

    /// `[A-Za-z][A-Za-z0-9-]*`.
    private static func isVariableName(_ text: String) -> Bool {
        guard let first = text.utf8.first, isLetter(first) else { return false }
        return text.utf8.allSatisfy { isLetter($0) || isDigit($0) || $0 == 0x2D }
    }

    private static func isLetter(_ byte: UInt8) -> Bool { (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) }
    private static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
}

// MARK: - Private: paths, stamps and the descriptor-relative folder

/// Every cut, comparison and prefix by bytes (round 6d, item 12: `HostPathBytes`).
private enum ProfilePaths {
    /// `path` made absolute-lexical by bytes (`HostPathBytes.lexical`: cut at 0x2F only); nil when it is not absolute,
    /// when a `..` would climb above `/` (the old normaliser clamped there), or when it holds a NUL. Every caller treats
    /// nil as a refusal (or, for a read of the app's own data root, as a failure).
    static func lexical(_ path: String) -> String? {
        guard path.utf8.first == HostPathBytes.slash else { return nil }
        return HostPathBytes.lexical(path)
    }

    static func join(_ directory: String, _ name: String) -> String {
        HostPathBytes.same(directory, "/") ? "/" + name : directory + "/" + name
    }

    /// The path above the last 0x2F; `/` for a top-level path or one without a slash.
    static func parent(_ path: String) -> String {
        HostPathBytes.parent(path) ?? "/"
    }

    /// The bytes after the last 0x2F.
    static func lastComponent(_ path: String) -> String {
        HostPathBytes.lastComponent(path)
    }

    /// Whole components by bytes (`HostPathBytes.isInside`); both absolute and already lexical (a location's paths are
    /// canonical; a value is made lexical before it is asked). Round 6d: this no longer normalises `root` itself.
    static func isInside(_ path: String, _ root: String) -> Bool {
        HostPathBytes.isInside(path, root: root)
    }

    static func isRepositoryKey(_ name: String) -> Bool {
        name.utf8.count == 16 && name.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// `realpath(3)`; nil when the path does not resolve, or (round 6d) when the result is not valid UTF-8 (never a
    /// U+FFFD substitute that names another file).
    static func realPath(_ path: String) -> String? {
        #if os(Windows)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        #else
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return HostPathBytes.validUTF8(UnsafeBufferPointer(start: resolved, count: strlen(resolved)).map {
            UInt8(bitPattern: $0)
        })
        #endif
    }

    /// `<dataRoot>/host-git`, lexically or through the data root's `realpath`, inside an agent-writable root. A path
    /// `lexical` refuses counts as exposed (refuses).
    static func isExposed(_ hostGitRoot: String, trust: HostGitTrustSnapshot) -> Bool {
        guard let lexicalRoot = lexical(hostGitRoot) else { return true }
        if trust.isInsideAgentWritableRoot(lexicalRoot) { return true }
        if let resolved = realPath(parent(hostGitRoot)), trust.isInsideAgentWritableRoot(join(resolved, "host-git")) {
            return true
        }
        return false
    }

    /// `~/` expanded with `HOME`; a relative path against `base`; nil for `~user`, `%(prefix)`, an empty value, a relative
    /// path with no base, or a path `lexical` refuses. Prefixes compared by bytes.
    static func expand(_ value: String, relativeTo base: String?) -> String? {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty, !bytes.starts(with: Array("%(".utf8)) else { return nil }
        if bytes == [0x7E] || bytes.starts(with: [0x7E, HostPathBytes.slash]) {
            let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
            return lexical(home + String(decoding: bytes.dropFirst(), as: UTF8.self))
        }
        if bytes.first == 0x7E { return nil }
        if bytes.first == HostPathBytes.slash { return lexical(value) }
        guard let base else { return nil }
        return lexical(join(base, value))
    }
}

/// Identity, size, modification and status-change time of one entry; nil when it is missing. The change time is kept
/// because an agent can rewrite a file in place and set its modification time back (fifth review, N6); it cannot set
/// the change time.
private struct ProfileFileStamp: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let size: Int64
    let seconds: Int64
    let nanoseconds: Int64
    var changeSeconds: Int64 = 0
    var changeNanoseconds: Int64 = 0

    /// `lstat` of `path`; with `following`, of its `realpath` (an origin file reached through a link).
    static func of(_ path: String, following: Bool = false) -> ProfileFileStamp? {
        let target: String
        if following {
            guard let resolved = ProfilePaths.realPath(path) else { return nil }
            target = resolved
        } else {
            target = path
        }
        #if os(Windows)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: target) else { return nil }
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return ProfileFileStamp(
            device: (attributes[.systemNumber] as? NSNumber)?.uint64Value ?? 0,
            inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
            size: (attributes[.size] as? NSNumber)?.int64Value ?? -1,
            seconds: Int64(modified.rounded(.down)), nanoseconds: Int64((modified - modified.rounded(.down)) * 1e9))
        #else
        var info = stat()
        guard lstat(target, &info) == 0 else { return nil }
        #if canImport(Darwin)
        let modified = info.st_mtimespec
        let changed = info.st_ctimespec
        #else
        let modified = info.st_mtim
        let changed = info.st_ctim
        #endif
        return ProfileFileStamp(
            device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(truncatingIfNeeded: info.st_ino),
            size: Int64(info.st_size), seconds: Int64(modified.tv_sec), nanoseconds: Int64(modified.tv_nsec),
            changeSeconds: Int64(changed.tv_sec), changeNanoseconds: Int64(changed.tv_nsec))
        #endif
    }
}

private enum ProfileEntry: Equatable {
    case missing
    case directory
    case regular
    case link(String)
    case other
}

/// A folder the app owns, opened `O_NOFOLLOW`; every entry below it is made and removed relative to it. On Windows the
/// handle is `HostGitDescriptorFiles`'s app-side handle and the entry calls fall back to Foundation by path.
private struct ProfileDirectory {
    enum RenameOutcome { case done, exists, failed }

    let path: String
    let handle: Int32

    static func open(_ path: String) throws -> ProfileDirectory {
        ProfileDirectory(path: path, handle: try HostGitDescriptorFiles.openDirectory(path, expected: nil))
    }

    func child(_ name: String) throws -> ProfileDirectory {
        ProfileDirectory(
            path: ProfilePaths.join(path, name), handle: try HostGitDescriptorFiles.openDirectory(named: name, in: handle))
    }

    func childCreating(_ name: String) throws -> ProfileDirectory {
        ProfileDirectory(
            path: ProfilePaths.join(path, name),
            handle: try HostGitDescriptorFiles.openOrCreateDirectory(named: name, in: handle, mode: 0o700))
    }

    func close() {
        HostGitDescriptorFiles.close(handle)
    }

    func makeDirectory(_ name: String) throws {
        #if os(Windows)
        try FileManager.default.createDirectory(atPath: ProfilePaths.join(path, name), withIntermediateDirectories: false)
        #else
        guard mkdirat(handle, name, 0o700) == 0 else { throw SessionFileOpen.Failure(code: errno) }
        #endif
    }

    func makeLink(_ name: String, target: String) throws {
        #if os(Windows)
        try FileManager.default.createSymbolicLink(atPath: ProfilePaths.join(path, name), withDestinationPath: target)
        #else
        guard symlinkat(target, handle, name) == 0 else { throw SessionFileOpen.Failure(code: errno) }
        #endif
    }

    /// A new regular file (`O_CREAT | O_EXCL | O_NOFOLLOW`, mode 0600), written and `fsync`ed.
    func writeNewFile(_ name: String, _ data: Data) throws {
        #if os(Windows)
        let file = ProfilePaths.join(path, name)
        guard !FileManager.default.fileExists(atPath: file) else { throw SessionFileOpen.Failure(code: EEXIST) }
        try data.write(to: URL(fileURLWithPath: file))
        #else
        var descriptor: Int32
        repeat {
            descriptor = openat(handle, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else { throw SessionFileOpen.Failure(code: errno) }
        defer { HostGitDescriptorFiles.close(descriptor) }
        let bytes = [UInt8](data)
        var offset = 0
        while offset < bytes.count {
            let count = bytes[offset...].withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw SessionFileOpen.Failure(code: errno)
            }
            offset += count
        }
        guard fsync(descriptor) == 0 else { throw SessionFileOpen.Failure(code: errno) }
        #endif
    }

    /// A regular file's bytes; nil when it is missing or not a regular file of at most `limit` bytes.
    func read(_ name: String, limit: Int) -> Data? {
        try? HostGitDescriptorFiles.readRegularFile(named: name, in: handle, limit: limit)
    }

    func entry(_ name: String) -> ProfileEntry {
        #if os(Windows)
        let file = ProfilePaths.join(path, name)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file) else { return .missing }
        switch attributes[.type] as? FileAttributeType {
        case .typeDirectory?: return .directory
        case .typeRegular?: return .regular
        case .typeSymbolicLink?:
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: file) else { return .other }
            return .link(target)
        default: return .other
        }
        #else
        var info = stat()
        guard fstatat(handle, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return (errno == ENOENT || errno == ENOTDIR) ? .missing : .other
        }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            return .directory
        case S_IFREG:
            return .regular
        case S_IFLNK:
            var buffer = [CChar](repeating: 0, count: 4097)
            let count = readlinkat(handle, name, &buffer, 4096)
            guard count >= 0 else { return .other }
            return .link(String(decoding: buffer[0..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self))
        default:
            return .other
        }
        #endif
    }

    /// Recursively, links removed as entries; a missing entry is not an error.
    func remove(_ name: String) throws {
        try HostGitDescriptorFiles.removeTree(named: name, in: handle)
    }

    /// The names of this folder's entries (not `.` and `..`), read through the descriptor; empty when it cannot be
    /// listed. A name that is not UTF-8 is left out (the app writes none).
    func names() -> [String] {
        #if os(Windows)
        return (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        #else
        let copy = dup(handle)
        guard copy >= 0 else { return [] }
        guard let stream = fdopendir(copy) else {
            HostGitDescriptorFiles.close(copy)
            return []
        }
        // `closedir` closes the duplicate; this folder's descriptor stays open and is rewound first.
        defer { _ = closedir(stream) }
        rewinddir(stream)
        var names: [String] = []
        while let entry = readdir(stream) {
            var raw = entry.pointee.d_name
            let bytes: [UInt8] = withUnsafeBytes(of: &raw) { buffer in
                var result: [UInt8] = []
                for byte in buffer {
                    if byte == 0 { break }
                    result.append(byte)
                }
                return result
            }
            guard bytes != [0x2E], bytes != [0x2E, 0x2E] else { continue }
            if let name = String(bytes: bytes, encoding: .utf8) { names.append(name) }
        }
        return names
        #endif
    }

    /// Seconds since `name` (no link followed) was last modified; nil when it cannot be read.
    func age(_ name: String, now: Date) -> TimeInterval? {
        #if os(Windows)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: ProfilePaths.join(path, name)),
              let modified = attributes[.modificationDate] as? Date
        else { return nil }
        return now.timeIntervalSince(modified)
        #else
        var info = stat()
        guard fstatat(handle, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        #if canImport(Darwin)
        let modified = info.st_mtimespec
        #else
        let modified = info.st_mtim
        #endif
        return now.timeIntervalSince1970 - (Double(modified.tv_sec) + Double(modified.tv_nsec) / 1e9)
        #endif
    }

    func rename(_ name: String, to target: String) -> RenameOutcome {
        #if os(Windows)
        let destination = ProfilePaths.join(path, target)
        if FileManager.default.fileExists(atPath: destination) { return .exists }
        do {
            try FileManager.default.moveItem(atPath: ProfilePaths.join(path, name), toPath: destination)
            return .done
        } catch {
            return .failed
        }
        #else
        if renameat(handle, name, handle, target) == 0 { return .done }
        return (errno == EEXIST || errno == ENOTEMPTY) ? .exists : .failed
        #endif
    }

    /// git's lock protocol (3.12.2): `<name>.lock` created exclusively, written, `fsync`ed and renamed onto `name`. A lock
    /// held for more than two seconds is never broken: the refresh fails instead.
    func replaceUnderLock(_ name: String, _ data: Data) throws {
        let lock = try HostGitDescriptorFiles.lock(named: name, in: handle, retryFor: 2)
        do {
            try HostGitDescriptorFiles.commitLock(named: name, in: handle, lockDescriptor: lock, contents: data)
        } catch {
            HostGitDescriptorFiles.abandonLock(named: name, in: handle, lockDescriptor: lock)
            throw error
        }
    }
}

// MARK: - Private: caches

/// What decides whether an existing `S` is still fresh (3.12.2's stamps, plus every other input of its text).
private struct ProfileInputs: Equatable, Sendable {
    let common: SessionFileOpen.Identity
    let admin: SessionFileOpen.Identity?
    let config: ProfileFileStamp?
    let exclude: ProfileFileStamp?
    let worktreeConfig: ProfileFileStamp?
    let namedFiles: [ProfileNamedStamp]
    let userListing: [UInt8]
    let keepsRepositoryPrograms: Bool
    let lfsFilter: [HostGitKeyValue]
    let agentWritableRoots: [String]
    let workTree: String?

    func with(namedFiles: [ProfileNamedStamp]) -> ProfileInputs {
        ProfileInputs(
            common: common, admin: admin, config: config, exclude: exclude, worktreeConfig: worktreeConfig,
            namedFiles: namedFiles, userListing: userListing, keepsRepositoryPrograms: keepsRepositoryPrograms,
            lfsFilter: lfsFilter, agentWritableRoots: agentWritableRoots, workTree: workTree)
    }
}

private struct ProfileNamedStamp: Equatable, Sendable {
    let path: String
    let stamp: ProfileFileStamp?
}

private struct CachedProfile: Sendable {
    let inputs: ProfileInputs
    let location: HostGitReadLocation
    /// The bytes the builder rendered into `config`, `global` and `config.worktree-carried` (nil: the file must be
    /// absent). git writes `S/config` itself during a call (fifth review, S2: `sparse-checkout` wrote
    /// `extensions.worktreeConfig` there), so the fast path compares these with the files before it trusts the stamps.
    let rendered: [String: Data?]
}

/// The last build of each `S` in this process, by its path. A new process refreshes each `S` on its first call.
private final class ProfileCache: @unchecked Sendable {
    static let shared = ProfileCache()
    private let lock = NSLock()
    private var profiles: [String: CachedProfile] = [:]
    private var verifiedGlobals: [String: Data] = [:]
    /// The object format (as git reads it, `RepositoryFormat.effective`) last rendered for each repository key in this
    /// process. Never forgotten while the process runs: a restart is what accepts a changed format.
    private var formats: [String: String] = [:]

    func profile(_ path: String) -> CachedProfile? {
        lock.withLock { profiles[path] }
    }

    func format(_ repositoryKey: String) -> String? {
        lock.withLock { formats[repositoryKey] }
    }

    func storeFormat(_ repositoryKey: String, _ format: String) {
        lock.withLock { formats[repositoryKey] = format }
    }

    func store(_ path: String, _ profile: CachedProfile) {
        lock.withLock { profiles[path] = profile }
    }

    func forget(below folder: String) {
        lock.withLock { profiles = profiles.filter { !ProfilePaths.isInside($0.key, folder) } }
    }

    func verifiedGlobal(_ path: String) -> Data? {
        lock.withLock { verifiedGlobals[path] }
    }

    func storeVerifiedGlobal(_ path: String, _ data: Data) {
        lock.withLock { verifiedGlobals[path] = data }
    }
}

/// Round 6d (item 9, honest-use review T6): the name of the extension that made the last build of each repository's
/// profile fail (`unknownExtension`), keyed by the common directory's bytes; the name only (the part after
/// `extensions.`, lower case as git lists it), never a value. Bounded: at most 256 repositories, the oldest dropped.
private actor UnknownExtensionNames {
    static let shared = UnknownExtensionNames()
    private var names: [HostPathBytes.PathKey: String] = [:]
    private var order: [HostPathBytes.PathKey] = []

    /// `name` nil (an extension with a subsection, which git does not know either) forgets any earlier name.
    func record(_ name: String?, commonDirectory: String) {
        let key = HostPathBytes.PathKey(commonDirectory)
        guard let name else {
            names[key] = nil
            return
        }
        if names[key] == nil {
            order.append(key)
            if order.count > 256 { names[order.removeFirst()] = nil }
        }
        names[key] = name
    }

    func name(commonDirectory: String) -> String? {
        names[HostPathBytes.PathKey(commonDirectory)]
    }
}

/// The user's system and global listing per working directory, with 3.6.5's rule: 5 minutes, and dropped when a watched
/// file's identity, size or modification time changes. Its lock is never held across an await.
///
/// Round 6f (integration 5a open item f): the two caches of the user's settings, side by side (the same table is in
/// `HostGitUserProgramCache`'s doc comment and in plan 3.12.2).
///
/// | cache | key | watches (stamp: size + mtime; a missing file is a stamp) | lifetime |
/// |---|---|---|---|
/// | `HostGitUserProgramCache` | git directory (bytes) | `~/.gitconfig`, `$XDG_CONFIG_HOME/git/config` (HOME/XDG from `HostGitReadRepository.userFileEnvironment`), `<C>/config`, `<G>/config.worktree`, every origin file the listing named | 300 s |
/// | `UserListingCache` | working directory | the same two user files (same environment), every origin file the listing named | 300 s |
///
/// Neither watches a file a test names only through `GIT_CONFIG_GLOBAL` without binding HOME (E19).
///
/// Round 6g (decision a1, H3-D133 revised; review RC, RC6f-5): what each listing makes git read.
/// - `listing` (outside every root, and the no-location file): `arguments` in the given folder. In a work tree git reads
///   the system file, the global files and the repository's own config files, each WITH their includes.
/// - `scopedListing` (inside agent-writable roots), two calls through the same probe, keyed `"scoped\0" + cwd`:
///   A, `arguments` in the app's empty folder (`HostGitExecutables.emptyWorkingDirectory`, no repository): the system and
///   global files with their includes and no repository; only its `system` records are kept (a `gitdir:` section of the
///   system file never applies there). B, `globalArguments` in the work tree: the global file with its includes, its
///   `includeIf` evaluated against this repository; only its `global` records are kept. Neither opens a file the
///   repository's config includes. git still reads `<C>/config` itself (repository format, no includes) and
///   `<G>/config.worktree` at start-up; both are checked absent or regular by the resolver first (`ResolverNames`,
///   H3-D150). Every probe runs `git --no-pager`: `config --list` would otherwise read the pager setting through
///   `read_early_config`, which follows the repository's includes, before `--global` applies.
/// The output is A's `system` triplets then B's `global` triplets, each byte for byte as git printed it, so the parsers
/// see the same scopes and origins as in the single listing (git's `command` records, which no parser uses, are left
/// out). The watch set is the same rule as `listing`'s: the two user files and every origin file of the output, so a file
/// the user's global file includes (an origin of B) is watched and its change drops the entry.
private final class UserListingCache: @unchecked Sendable {
    static let shared = UserListingCache()
    static let lifetime: TimeInterval = 300
    static let arguments = ["config", "--show-scope", "--show-origin", "--includes", "-z", "--list"]
    /// Round 6g: listing B of `scopedListing`. Must equal the runner's one `--global` probe form
    /// (`GitRunner.HostGitArgs.globalListing`, byte for byte), or the probe refuses it.
    static let globalArguments = ["config", "--global", "--includes", "--show-scope", "--show-origin", "-z", "--list"]
    /// Round 6g: the cache key prefix of `scopedListing`; a NUL never occurs in a path, so it never equals a `listing` key.
    static let scopedKeyPrefix = "scoped\u{0}"
    /// Round 6h (Y6g-8): the cache key prefix of `scopedListing`'s listing A, apart from every other key (a NUL again).
    static let systemKeyPrefix = "scoped-system\u{0}"

    private struct Entry {
        let output: [UInt8]
        let taken: Date
        let watched: [ProfileNamedStamp]
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    static func listing(
        cwd: String, cached: Bool, probe: @Sendable ([String], String) async throws -> String
    ) async throws -> [UInt8] {
        if cached, let output = shared.valid(cwd) { return output }
        let output: [UInt8]
        do {
            let text = try await probe(arguments, cwd)
            output = Array(text.utf8)
        } catch {
            // Integration 6c (step 6 (a), approved): which probe error ended the listing, by its type and enum case only
            // (no path, no git output), so this `unreadableConfig` fallback is no longer untraced.
            let mirror = Mirror(reflecting: error)
            HostGitNotices.log(
                "hostgit.read.listing event=probe-failed error=\(type(of: error))."
                    + (mirror.displayStyle == .enum ? (mirror.children.first?.label ?? "case") : "-"), dedupeKey: nil)
            throw HostGitProfileFailure.unreadableConfig
        }
        if cached { shared.store(cwd, output) }
        return output
    }

    /// Round 6g (decision a1): the user's own scopes for a location inside agent-writable roots, in two calls (the type's
    /// doc). A failing A (or no empty folder) is `unreadableConfig`. A failing B is an empty global scope when A listed no
    /// `global` record (no global file: `--global` exits 128 for a missing file, and telling that apart from another
    /// failure would need git's localized stderr), and `unreadableConfig` otherwise.
    ///
    /// Round 6h (review Y, Y6g-8): A names no repository, so its output cannot differ from one work tree to the next. It
    /// is cached on its own, under `systemKeyPrefix` + the empty folder + `rootsKey` (the caller's agent-writable roots),
    /// with the same watch set as every entry (the two user files and every origin file of its output): once per process
    /// per change of the user's files (or of the roots), not once per work tree. The roots are part of the key only so
    /// that a process whose probes differ per root set (the test bundle's stand-ins) never shares an A between them;
    /// nothing in A depends on them.
    ///
    /// Round 6h (review Y, Y-XDG; integration 6b, fact M3): with both `~/.gitconfig` and the XDG file
    /// (`$XDG_CONFIG_HOME/git/config`, else `$HOME/.config/git/config`) present, `--global` reads only `~/.gitconfig`
    /// (git 2.54), so B lists nothing of the XDG file. When no B record's origin is that file and A holds `global` records
    /// whose origin is exactly `file:` + that path (by bytes), those records go between A's `system` records and B's, git's
    /// own order. HOME and XDG_CONFIG_HOME are `HostGitReadRepository.userFileEnvironment`'s: the app's own process
    /// environment, which the runner's probe hands git unchanged (`HostGitHardening.baseEnvironment` inherits both). What
    /// stays lost of the XDG file: its `includeIf "gitdir:…"`/`"onbranch:…"` sections (A names no repository) and what its
    /// own `include`s bring in (those records carry the included file's origin).
    static func scopedListing(
        cwd: String, rootsKey: String, cached: Bool, probe: @Sendable ([String], String) async throws -> String
    ) async throws -> [UInt8] {
        let key = scopedKeyPrefix + cwd
        if cached, let output = shared.valid(key) { return output }
        let empty: String
        do {
            empty = try HostGitExecutables.emptyWorkingDirectory()
        } catch {
            throw HostGitProfileFailure.unreadableConfig
        }
        let systemKey = systemKeyPrefix + empty + "\u{0}" + rootsKey
        let systemListing: [UInt8]
        if cached, let output = shared.valid(systemKey) {
            systemListing = output
        } else {
            do {
                let text = try await probe(arguments, empty)
                systemListing = Array(text.utf8)
            } catch {
                throw HostGitProfileFailure.unreadableConfig
            }
            if cached { shared.store(systemKey, systemListing) }
        }
        let systemRecords = UserRecord.raw(systemListing)
        let globalListing: [UInt8]
        do {
            let text = try await probe(globalArguments, cwd)
            globalListing = Array(text.utf8)
        } catch {
            guard !systemRecords.contains(where: { $0.hasScope("global") }) else {
                throw HostGitProfileFailure.unreadableConfig
            }
            globalListing = []
        }
        let globalRecords = UserRecord.raw(globalListing).filter { $0.hasScope("global") }
        var output: [UInt8] = []
        for record in systemRecords where record.hasScope("system") { output += record.bytes }
        // Y-XDG: the XDG file's own records from A, when B read the other file.
        if let xdgFile = userConfigFiles().last {
            let xdgOrigin = Array(("file:" + xdgFile).utf8)
            if !globalRecords.contains(where: { $0.origin == xdgOrigin }) {
                for record in systemRecords where record.hasScope("global") && record.origin == xdgOrigin {
                    output += record.bytes
                }
            }
        }
        for record in globalRecords { output += record.bytes }
        if cached { shared.store(key, output) }
        return output
    }

    private func valid(_ cwd: String) -> [UInt8]? {
        lock.withLock {
            guard let entry = entries[cwd], Date().timeIntervalSince(entry.taken) < Self.lifetime,
                  entry.watched.allSatisfy({ ProfileFileStamp.of($0.path, following: true) == $0.stamp })
            else { return nil }
            return entry.output
        }
    }

    private func store(_ cwd: String, _ output: [UInt8]) {
        var paths = Set(Self.userConfigFiles())
        for record in UserRecord.records(output) {
            if let origin = record.originPath { paths.insert(origin) }
        }
        let watched = paths.sorted().map { ProfileNamedStamp(path: $0, stamp: ProfileFileStamp.of($0, following: true)) }
        lock.withLock { entries[cwd] = Entry(output: output, taken: Date(), watched: watched) }
    }

    /// The user's global config files git reads (`~/.gitconfig`, and `$XDG_CONFIG_HOME/git/config` or
    /// `~/.config/git/config`). Round 6d: also read by `ignoredGlobalConfig` (the builder, same file).
    static func userConfigFiles() -> [String] {
        let environment = HostGitReadRepository.userFileEnvironment
        let home = environment["HOME"] ?? NSHomeDirectory()
        let xdg = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.config"
        return [home + "/.gitconfig", xdg + "/git/config"]
    }
}

/// One record of `git config --show-scope --show-origin -z --list`: `<scope>\0<origin>\0<key>[\n<value>]\0`, split on
/// bytes.
private struct UserRecord {
    let scope: String
    let origin: String
    let entry: HostGitKeyValue

    /// The path of a `file:` origin; nil for a blob, standard input or the command line.
    var originPath: String? {
        // By bytes (round 6d): the scheme is ASCII, and the path after it is cut by bytes, not by clusters.
        let bytes = Array(origin.utf8)
        let scheme = Array("file:".utf8)
        guard bytes.starts(with: scheme), bytes.count > scheme.count else { return nil }
        return String(decoding: bytes[scheme.count...], as: UTF8.self)
    }

    static func records(_ output: [UInt8]) -> [UserRecord] {
        var fields = output.split(separator: 0, omittingEmptySubsequences: false)
        // Only NUL-terminated fields count.
        if !fields.isEmpty { fields.removeLast() }
        var records: [UserRecord] = []
        var index = 0
        while index + 2 < fields.count {
            let listed = HostGitReadRepository.parseListing(Array(fields[index + 2]) + [0])
            // Round 6d (item 12): a scope or origin that is not valid UTF-8 is never decoded with a replacement character
            // (the origin would then name another file): such a record is left out, as an origin that cannot be placed.
            if let entry = listed.first, let scope = HostPathBytes.validUTF8(fields[index]),
               let origin = HostPathBytes.validUTF8(fields[index + 1])
            {
                records.append(UserRecord(scope: scope, origin: origin, entry: entry))
            }
            index += 3
        }
        return records
    }

    /// Round 6g (decision a1): one record of the listing as git printed it: its scope field and the whole NUL-terminated
    /// triplet (`<scope>\0<origin>\0<key>[\n<value>]\0`), byte for byte.
    struct Raw {
        let scope: [UInt8]
        /// Round 6h (Y-XDG): the origin field as git printed it (`file:<path>`, …), by bytes.
        let origin: [UInt8]
        let bytes: [UInt8]

        /// By bytes.
        func hasScope(_ name: String) -> Bool { scope == Array(name.utf8) }
    }

    /// Round 6g (decision a1): `output` cut into raw triplets exactly as `records` cuts it (only NUL-terminated fields
    /// count, three per record, a trailing incomplete record left out), nothing decoded, so a listing put together from
    /// raw triplets parses into the same records as the listings they came from.
    static func raw(_ output: [UInt8]) -> [Raw] {
        var fields = output.split(separator: 0, omittingEmptySubsequences: false)
        if !fields.isEmpty { fields.removeLast() }
        var result: [Raw] = []
        var index = 0
        while index + 2 < fields.count {
            let scope = Array(fields[index])
            let origin = Array(fields[index + 1])
            var bytes: [UInt8] = []
            for field in fields[index...(index + 2)] {
                bytes.append(contentsOf: field)
                bytes.append(0)
            }
            result.append(Raw(scope: scope, origin: origin, bytes: bytes))
            index += 3
        }
        return result
    }

    /// Scope system or global, from a file that resolves, outside every agent-writable root and outside the location's
    /// common directory, git directory and work tree (3.6.5's provenance rule). An origin that cannot be placed is not kept.
    func isUsers(location: HostGitLocation?, trust: HostGitTrustSnapshot) -> Bool {
        guard scope == "system" || scope == "global", let path = originPath, path.utf8.first == HostPathBytes.slash,
              let resolved = ProfilePaths.realPath(path),
              let lexicalPath = ProfilePaths.lexical(path), let lexicalResolved = ProfilePaths.lexical(resolved)
        else { return false }
        for candidate in [lexicalPath, lexicalResolved] {
            if trust.isInsideAgentWritableRoot(candidate) { return false }
            guard let location else { continue }
            if ProfilePaths.isInside(candidate, location.commonDirectory)
                || ProfilePaths.isInside(candidate, location.gitDirectory)
            {
                return false
            }
            if let workTree = location.workTree, ProfilePaths.isInside(candidate, workTree) { return false }
        }
        return true
    }
}

// MARK: - Private: the builder

/// What one run of the builder gives `readLocation`.
private struct BuiltProfile: Sendable {
    let location: HostGitReadLocation
    /// `built`, `refreshed` or `joined`; nil when the existing `S` was fresh (nothing logged).
    let event: String?
    let reason: String
    let dropped: Int
}

/// Everything one `S` is made of, derived before anything is written.
private struct ProfileContent {
    var configEntries: [HostGitKeyValue] = []
    var worktreeEntries: [HostGitKeyValue]?
    var globalEntries: [HostGitKeyValue] = []
    /// Under `S/info`: `exclude`, `excludes-repository`, `attributes-repository`.
    var copies: [String: Data] = [:]
    var namedFiles: [ProfileNamedStamp] = []
    var requiredFilters: [String] = []
    var isPartialClone = false
    var partialCloneFetchMatchesPlainGit = true
    var stagingUnavailable: HostGitProfileFailure?
    var dropped = 0
    /// The object format git reads from the rendered `S/config` (`sha1` or `sha256`).
    var objectFormat = "sha1"
    /// Round 6d (item 10a): `repository` or `global` when git outside the app would run hooks here; nil when none.
    var hooksDetail: String?
    /// The value of the `core.hooksPath` that makes `hooksDetail` (the repository's, or the user's global one); "" when
    /// it is a hooks folder of the repository; nil when `hooksDetail` is nil. Only for the once-only memory of the hooks
    /// notice (`HostGitHooksNoticeMemory`), which stores a hash of it and never the value.
    var hooksSetting: String?
    /// Round 6d (item 10b): set when the user's global config file was dropped because it lies inside (or is reached
    /// through a link into) an agent-writable root: the common directory of the recorded project that holds it, or ""
    /// when none is known.
    var globalConfigIgnoredIn: String?
    /// H3 landing 1b: the repository's own remotes as shown data (never rendered into `S`).
    var repositoryRemotes: [HostGitRepositoryRemote] = []
    /// S3: the repository marks itself a partial clone, and its filter spec when it parses (see `HostGitReadLocation`).
    var repositoryMarksPartialClone = false
    var partialCloneFilterSpec: String?
    /// True when the origin pin governs the location (no repository routing key was carried).
    var governedByThePin = false
}

private enum ProfileBuilder {
    /// The links of 3.12.2, each to the same name in `C` (dangling when absent).
    static let links = ["HEAD", "objects", "refs", "packed-refs", "reftable", "worktrees", "rr-cache", "lfs", "shallow"]
    /// Round 6d (item 5): `excludes-none` and `attributes-none`, the empty files `S/global` names for a user who has no
    /// usable excludes or attributes file.
    static let copyNames = ["exclude", "excludes-repository", "attributes-repository", "excludes-none", "attributes-none"]
    /// Round 6d (item 5): each user-file key, git's default file name under `git/` in the config home, and the empty
    /// copy that stands in for none.
    static let userFileKeys = [
        ("core.excludesfile", "ignore", "excludes-none"), ("core.attributesfile", "attributes", "attributes-none"),
    ]
    static let configLimit = HostGitReadRepository.repositoryConfigLimit
    static let copyLimit = 64 * 1024
    static let profileFileLimit = 4 << 20
    static let maxRequiredFilters = 16

    enum ProfileState: Equatable { case missing, notDirectory, valid, invalid }

    static func run(
        location: HostGitLocation, userPrograms: HostGitUserPrograms, trust: HostGitTrustSnapshot,
        keepsRepositoryPrograms: Bool, dataRoot: URL, lockContext: HostGitRepositoryFileLock.Context,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async -> Result<BuiltProfile, HostGitProfileFailure> {
        do {
            let built = try await buildOrRefresh(
                location: location, userPrograms: userPrograms, trust: trust,
                keepsRepositoryPrograms: keepsRepositoryPrograms, dataRoot: dataRoot, lockContext: lockContext,
                probe: probe)
            return .success(built)
        } catch let failure as HostGitProfileFailure {
            return .failure(failure)
        } catch {
            return .failure(.buildFailed)
        }
    }

    private static func buildOrRefresh(
        location: HostGitLocation, userPrograms: HostGitUserPrograms, trust: HostGitTrustSnapshot,
        keepsRepositoryPrograms: Bool, dataRoot: URL, lockContext: HostGitRepositoryFileLock.Context,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async throws -> BuiltProfile {
        let common = location.commonDirectory
        // Step 5a of 3.5.1 before every build and refresh: no link of `S` names a link.
        if HostGitLocationResolver.checkCommonDirectoryChildren(common) != nil { throw HostGitProfileFailure.buildFailed }
        guard let identity = HostGitLocationResolver.identity(of: location) else { throw HostGitProfileFailure.buildFailed }
        let adminName: String?
        do {
            adminName = try HostGitProfile.listedAdminDirectoryName(location: location, identity: identity)
        } catch {
            throw HostGitProfileFailure.buildFailed
        }
        let profilePath = HostGitProfile.profileDirectory(
            commonDirectory: common, adminDirectoryName: adminName, dataRoot: dataRoot)
        let repositoryFolderPath = ProfilePaths.parent(profilePath)
        let profileName = ProfilePaths.lastComponent(profilePath)
        let hostGitRoot = ProfilePaths.parent(repositoryFolderPath)
        if ProfilePaths.isExposed(hostGitRoot, trust: trust) { throw HostGitProfileFailure.dataRootExposed }

        // Round 6g (decision a1, H3-D133 revised; review RC, RC6f-5): the user's own system and global records. Inside
        // agent-writable roots git is never asked for the repository's config with its includes here (E on 2.47.3: an
        // include naming a FIFO held `git config --includes --list` in the work tree until the probe's 60 s, with this
        // repository's lock held): the system scope comes from a listing in the app's empty folder, the global scope
        // from `--global --includes` in the work tree, both `git --no-pager` (`userScopeListing`). The repository's own
        // entries are read apart, with `--file` and no include (`listRepositoryFile`). Outside every root the single
        // listing in the work tree is unchanged.
        let listing = try await HostGitReadRepository.userScopeListing(
            location: location, trust: trust, cached: true, probe: probe)
        let cached = ProfileCache.shared.profile(profilePath)
        // The stamps are taken before anything is read, so a change after them shows at the next call.
        var inputs = takeInputs(
            location: location, identity: identity, namedFiles: cached?.inputs.namedFiles.map(\.path) ?? [],
            listing: listing, keepsRepositoryPrograms: keepsRepositoryPrograms, lfsFilter: userPrograms.lfsFilter,
            trust: trust)

        let folder = try openRepositoryFolder(
            hostGitRoot: hostGitRoot, name: ProfilePaths.lastComponent(repositoryFolderPath))
        defer { folder.close() }
        var state = profileState(in: folder, name: profileName, commonDirectory: common)
        // Fresh only when the stamps match AND the files still hold the bytes this builder rendered: git can write
        // `S/config` during a call (fifth review, S2), and nothing else would ever re-derive it. The fast path takes no
        // cross-process lock: it only compares bytes, and every write of `S` (by this process or another) lands by rename
        // (`fill` into a sibling renamed onto `S`, `replaceUnderLock` through `<file>.lock`), so it never reads a
        // half-written file. A file another process re-renders right after the comparison is the "calls prepared earlier
        // use it" case: one call, as with git's own write.
        if let cached, cached.inputs == inputs, state == .valid,
           renderedFilesMatch(cached.rendered, folder: folder, name: profileName)
        {
            // `S/worktrees` must not dangle on any call (the SDK's fix note, I1): a plain `worktree prune` removes an
            // emptied `<C>/worktrees` without changing any stamp.
            ensureWorktreesDirectory(common, expected: identity.common)
            return BuiltProfile(location: cached.location, event: nil, reason: "-", dropped: 0)
        }

        // The slow path holds `P/.lock` (the cross-process half, after the in-process lock `readLocation` holds) from here
        // to its last write (delta review 5, N4). Another app process inside a journaled config-writing call holds it from
        // before git starts to the replay, so this build waits for that replay instead of rendering `S/config` again over
        // what git wrote there. The stamps and the state are taken again under it: the replay may have changed
        // `<C>/config`, and the other process may have built `S` meanwhile.
        let repositoryKey = HostGitProfile.repositoryKey(commonDirectory: common)
        // Round 6d (item 6): the call's one deadline (`lockContext`, taken before the in-process wait); not taken by it
        // is `repositoryBusy` (M26), a `P/.lock` that cannot be used stays `buildFailed`.
        let fileLock: HostGitRepositoryFileLock
        switch await HostGitRepositoryLock.forRepository(hash: repositoryKey).takeFileLockOutcome(
            dataRoot: dataRoot, site: "build", context: lockContext)
        {
        case .taken(let taken): fileLock = taken
        case .busy: throw HostGitProfileFailure.repositoryBusy
        case .refused: throw HostGitProfileFailure.buildFailed
        }
        defer { fileLock.release() }
        inputs = takeInputs(
            location: location, identity: identity, namedFiles: cached?.inputs.namedFiles.map(\.path) ?? [],
            listing: listing, keepsRepositoryPrograms: keepsRepositoryPrograms, lfsFilter: userPrograms.lfsFilter,
            trust: trust)
        state = profileState(in: folder, name: profileName, commonDirectory: common)
        if let cached, cached.inputs == inputs, state == .valid,
           renderedFilesMatch(cached.rendered, folder: folder, name: profileName)
        {
            ensureWorktreesDirectory(common, expected: identity.common)
            return BuiltProfile(location: cached.location, event: nil, reason: "-", dropped: 0)
        }

        let emptyDirectory: String
        do {
            emptyDirectory = try HostGitExecutables.emptyWorkingDirectory()
        } catch {
            throw HostGitProfileFailure.buildFailed
        }
        let content = try await makeContent(
            location: location, identity: identity, profilePath: profilePath, userPrograms: userPrograms, trust: trust,
            keepsRepositoryPrograms: keepsRepositoryPrograms, listing: listing, folder: folder,
            emptyDirectory: emptyDirectory, probe: probe)
        // A repository's object format does not change in honest use (it cannot be converted in place), and the index
        // guard parses the index with the id length it read from `S/config` before the call: a format other than the one
        // this process last rendered for the repository is refused until the app restarts (fix of the index guard's
        // round; a version raised from 0 to 1, which `fetch --filter` does, changes no format and is not refused).
        if let previous = ProfileCache.shared.format(repositoryKey), previous != content.objectFormat {
            HostGitNotices.log(
                "hostgit.read.profile repo=\(HostGitNotices.repositoryHash(commonDirectory: common)) event=fallback "
                    + "reason=object-format-changed dropped=0",
                dedupeKey: "hostgit.read.profile.object-format-changed.\(repositoryKey)")
            throw HostGitProfileFailure.unreadableConfig
        }
        let event: String
        switch state {
        case .missing:
            event = try await build(
                content, folder: folder, name: profileName, commonDirectory: common, commonIdentity: identity.common,
                emptyDirectory: emptyDirectory, probe: probe)
        case .notDirectory:
            // Only the app writes here: a stray entry at the name is removed, then `S` is built.
            do {
                try folder.remove(profileName)
            } catch {
                throw HostGitProfileFailure.buildFailed
            }
            event = try await build(
                content, folder: folder, name: profileName, commonDirectory: common, commonIdentity: identity.common,
                emptyDirectory: emptyDirectory, probe: probe)
        case .valid, .invalid:
            try await refresh(
                content, folder: folder, name: profileName, commonDirectory: common, commonIdentity: identity.common,
                emptyDirectory: emptyDirectory, probe: probe, repairsLinks: true)
            event = "refreshed"
        }
        ProfileCache.shared.storeFormat(repositoryKey, content.objectFormat)
        // Each build or refresh sweeps the `S` of vanished admin directories (3.12.2), and old scratch entries; data only,
        // so a failure is not the call's.
        try? HostGitProfile.sweep(location: location, dataRoot: dataRoot)
        sweepLeftovers(in: folder)
        sweepReplayCopies(hostGitRoot: hostGitRoot)

        let readLocation = HostGitReadLocation(
            commonDirectory: profilePath, globalConfigPath: ProfilePaths.join(profilePath, "global"),
            requiredFilters: content.requiredFilters, isPartialClone: content.isPartialClone,
            partialCloneFetchMatchesPlainGit: content.partialCloneFetchMatchesPlainGit,
            stagingUnavailable: content.stagingUnavailable, repositoryRemotes: content.repositoryRemotes,
            repositoryMarksPartialClone: content.repositoryMarksPartialClone,
            partialCloneFilterSpec: content.partialCloneFilterSpec)
        ProfileCache.shared.store(
            profilePath,
            CachedProfile(
                inputs: inputs.with(namedFiles: content.namedFiles), location: readLocation,
                rendered: try renderedFiles(content)))
        // Round 6d (item 10): once per repository (hooks) or per run (the global config), after `S` is in place.
        postOnceNotices(content, location: location)
        return BuiltProfile(
            location: readLocation, event: event, reason: content.stagingUnavailable?.rawValue ?? "-",
            dropped: content.dropped)
    }

    private static func takeInputs(
        location: HostGitLocation, identity: HostGitLocationIdentity, namedFiles: [String], listing: [UInt8],
        keepsRepositoryPrograms: Bool, lfsFilter: [HostGitKeyValue], trust: HostGitTrustSnapshot
    ) -> ProfileInputs {
        let common = location.commonDirectory
        return ProfileInputs(
            common: identity.common, admin: identity.admin,
            config: ProfileFileStamp.of(ProfilePaths.join(common, "config")),
            exclude: ProfileFileStamp.of(ProfilePaths.join(common, "info/exclude")),
            worktreeConfig: ProfileFileStamp.of(ProfilePaths.join(location.gitDirectory, "config.worktree")),
            namedFiles: namedFiles.map { ProfileNamedStamp(path: $0, stamp: ProfileFileStamp.of($0)) },
            userListing: listing, keepsRepositoryPrograms: keepsRepositoryPrograms, lfsFilter: lfsFilter,
            agentWritableRoots: trust.agentWritableRoots, workTree: location.workTree)
    }

    /// `<dataRoot>/host-git` (mode 0700), opened `O_NOFOLLOW`.
    private static func openHostGitRoot(_ hostGitRoot: String) throws -> ProfileDirectory {
        do {
            let dataRoot = ProfilePaths.parent(hostGitRoot)
            if !FileManager.default.fileExists(atPath: dataRoot) {
                try FileManager.default.createDirectory(atPath: dataRoot, withIntermediateDirectories: true)
            }
            #if os(Windows)
            if !FileManager.default.fileExists(atPath: hostGitRoot) {
                try FileManager.default.createDirectory(atPath: hostGitRoot, withIntermediateDirectories: false)
            }
            #else
            if mkdir(hostGitRoot, 0o700) != 0 && errno != EEXIST { throw SessionFileOpen.Failure(code: errno) }
            #endif
            return try ProfileDirectory.open(hostGitRoot)
        } catch {
            throw HostGitProfileFailure.buildFailed
        }
    }

    /// The per-repository folder `P` (mode 0700) in `<dataRoot>/host-git`, opened `O_NOFOLLOW`.
    private static func openRepositoryFolder(hostGitRoot: String, name: String) throws -> ProfileDirectory {
        let root = try openHostGitRoot(hostGitRoot)
        defer { root.close() }
        do {
            return try root.childCreating(name)
        } catch {
            throw HostGitProfileFailure.buildFailed
        }
    }

    /// Every entry of 3.12.2's table by `lstat`: each link naming exactly its target in `C`, `config` and `global`
    /// regular files, `info` (when present) a directory.
    private static func profileState(in folder: ProfileDirectory, name: String, commonDirectory: String) -> ProfileState {
        switch folder.entry(name) {
        case .missing: return .missing
        case .directory: break
        default: return .notDirectory
        }
        guard let profile = try? folder.child(name) else { return .invalid }
        defer { profile.close() }
        for link in links where profile.entry(link) != .link(ProfilePaths.join(commonDirectory, link)) {
            return .invalid
        }
        guard profile.entry("config") == .regular, profile.entry("global") == .regular else { return .invalid }
        switch profile.entry("info") {
        case .missing, .directory: return .valid
        default: return .invalid
        }
    }

    /// The bytes `fill` and `refresh` write for `content`'s three config files; nil for `config.worktree-carried` when
    /// it is not written.
    private static func renderedFiles(_ content: ProfileContent) throws -> [String: Data?] {
        var files: [String: Data?] = [
            "config": Data(try ProfileText.render(content.configEntries).utf8),
            "global": Data(try ProfileText.render(content.globalEntries).utf8),
        ]
        let worktree: Data? = try content.worktreeEntries.map { Data(try ProfileText.render($0).utf8) }
        files[HostGitReadRepository.worktreeKeysFileName] = .some(worktree)
        return files
    }

    /// Each file of `rendered`, read through a descriptor of `S` (no link followed, bounded), still holds exactly the
    /// rendered bytes, and a file rendered as absent is absent.
    private static func renderedFilesMatch(_ rendered: [String: Data?], folder: ProfileDirectory, name: String) -> Bool {
        guard !rendered.isEmpty, let profile = try? folder.child(name) else { return false }
        defer { profile.close() }
        for (file, expected) in rendered {
            if let expected {
                guard profile.read(file, limit: profileFileLimit) == expected else { return false }
            } else if profile.entry(file) != .missing {
                return false
            }
        }
        return true
    }

    // MARK: Content

    private static func makeContent(
        location: HostGitLocation, identity: HostGitLocationIdentity, profilePath: String,
        userPrograms: HostGitUserPrograms, trust: HostGitTrustSnapshot,
        keepsRepositoryPrograms: Bool, listing: [UInt8], folder: ProfileDirectory, emptyDirectory: String,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async throws -> ProfileContent {
        let common = location.commonDirectory
        var content = ProfileContent()
        // The git directory's own folder: the admin directory of a linked worktree, else C itself.
        let gitDirectoryIdentity = location.isLinkedWorktree ? identity.admin : identity.common

        // The repository's own files, read through a descriptor of the folder that passed the identity check (a parent
        // swapped since cannot redirect the read), copied and listed with `git config --file` (which follows no
        // include).
        let repository = try await listRepositoryFile(
            "config", in: common, expected: identity.common, folder: folder, emptyDirectory: emptyDirectory,
            probe: probe)
        // Round 6d (item 1, delta review 6 R6-1): whether the location lies inside an agent-writable root, as the resolver
        // decides it (the snapshot, or an earlier `resolve` of this process that found it inside one).
        let insideRoot = HostGitLocationResolver.appliesInsideRootChecks(to: location, trust: trust)
        for entry in repository {
            guard let key = ProfileKey(entry.key), key.section == "extensions", key.name != "worktreeconfig" else {
                continue
            }
            // Any other extension: git would refuse the repository with it and misread it without it (M11). Round 6d
            // (item 9, honest-use review T6): the refusal carries the extension's name (`UnknownExtensionNames`).
            if !HostGitProfileKeys.isCarried(entry.key) {
                await UnknownExtensionNames.shared.record(key.subsection == nil ? key.name : nil, commonDirectory: common)
                throw HostGitProfileFailure.unknownExtension
            }
            // A carried extension with a value that is more than a format or remote name (delta review 5, MF2): a
            // `refStorage` URI would move every ref the app reads and writes to the path it names, and a partial-clone
            // remote starting with `-` is an option of git's lazy fetch. Neither is dropped (git would then read the refs
            // in the other format, or miss the promisor): the repository gets M11, as for an extension the app does not
            // know.
            if ProfileKeyGuard.refusedValue(key, value: entry.value) {
                await UnknownExtensionNames.shared.record(key.name, commonDirectory: common)
                throw HostGitProfileFailure.unknownExtension
            }
            // Round 6d (item 1): inside an agent-writable root only the files backend is carried. git takes every line
            // of a reftable stack's `tables.list` as a path and deletes and locks through it, and a repository can
            // declare the format here while its `HEAD` looks like a files repository's (measured on 2.47.3: git then
            // uses the reftable backend), which the resolver's `HEAD` check does not see. `<C>/config` is the only file
            // git reads the format from (measured: not `config.worktree`, not an include). The value is never dropped
            // (git would then read the refs in the other format): the repository gets M11 with the extension's name.
            // Outside every root a reftable repository keeps working as before.
            if insideRoot, key.subsection == nil, key.name == "refstorage",
               !ProfileKeyGuard.isFilesRefFormat(entry.value)
            {
                await UnknownExtensionNames.shared.record(key.name, commonDirectory: common)
                throw HostGitProfileFailure.unknownExtension
            }
        }
        let worktreeConfig = repository
            .last(where: { ProfileKey($0.key)?.normalized == "extensions.worktreeconfig" })
            .map { gitBoolean($0.value) ?? false } ?? false
        // git reads this git directory's `config.worktree` only with the extension (step 0b).
        var own: [HostGitKeyValue] = []
        if worktreeConfig {
            own = try await listRepositoryFile(
                "config.worktree", in: location.gitDirectory, expected: gitDirectoryIdentity, folder: folder,
                emptyDirectory: emptyDirectory, probe: probe)
        }
        let repositorySources = repository + own

        content.dropped = repositorySources.filter { !HostGitProfileKeys.isCarried($0.key) && !isHandled($0.key) }.count
        // The two repository-format keys as git reads them, so the strict parser of `objectFormat(profile:)` reads the
        // format git reads (or the build fails where git itself would die).
        let format = try repositoryFormat(repository.filter { isCarriedFromRepository($0) }.map { capped($0) })
        content.objectFormat = format.objectFormat
        var carried = format.entries
        var ownCarried = own.filter { isCarriedFromRepository($0) }.map { capped($0) }
        // The origin pin rule (landing 1b; supersedes H3-D145's first-URL rule for non-exempt locations): no key that says where a network call goes or which
        // local refs it moves is carried from the repository for a location that is not exempt (pin rule P-5). A
        // `[remote "<URL>"]` section applies when that URL is the push target (fact F10), so the pinned address could
        // otherwise be redirected; `branch.*` upstreams and `remote.pushDefault` choose a remote; `lfs.url` and
        // `lfs.pushurl` choose the LFS server (the runner pins both). NOTHING of the repository's own promisor remote is
        // carried either (S3): an agent can mark any repository a partial clone and choose where its lazy fetches go.
        // The mark and the repository's filter spec are recorded as data (`repositoryMarksPartialClone`,
        // `partialCloneFilterSpec`); for a location with a registered pin the runner supplies one promisor remote of its
        // own making whose `url` is the pin's, and without a pin lazy fetching is switched off. The user's own files are
        // not touched (D-4). The repository's remotes stay available as shown data (`repositoryRemotes`) for the Remotes
        // card and the confirmation sheet; they never reach `S`.
        content.repositoryRemotes = capturedRepositoryRemotes(repositorySources)
        let partialMark = partialCloneMark(in: carried + ownCarried)
        content.repositoryMarksPartialClone = partialMark.marked
        content.partialCloneFilterSpec = partialMark.filter
        // The rule applies where an agent can write the repository: a location that lies inside an agent-writable root (the
        // call sites ask the same question, `AgentWritableFolders.contains`). A location outside every root that is not
        // recorded as exempt (a repository the app has no project for) is nobody's agent's to write: it keeps its remotes,
        // as plain git reads them, and the by-name calls its owner makes keep working.
        let governed = HostGitOriginPinRules.governs(
            location: location, keepsRepositoryPrograms: keepsRepositoryPrograms, trust: trust)
        content.governedByThePin = governed
        let entriesBeforeTheDrop = carried + ownCarried
        if governed {
            let beforeCount = carried.count + ownCarried.count
            carried = carried.filter { !isRoutingKeyFromRepository($0.key) && !isPartialCloneExtension($0.key) }
            ownCarried = ownCarried.filter { !isRoutingKeyFromRepository($0.key) && !isPartialCloneExtension($0.key) }
            content.dropped += beforeCount - carried.count - ownCarried.count
        } else if !keepsRepositoryPrograms {
            // Round 6g (review RC, RC6f-6; H3-D145), restored for a location the pin does not govern (a repository
            // outside every agent-writable root that the app has no exempt project for): with no push URL,
            // `git push <remote>` pushes to EVERY `url` value of the remote, so only the first `remote.<n>.url` per remote
            // of the repository's own files is carried; later ones are dropped and counted. The user's own `remote.*.url`
            // entries are never touched.
            var remotesWithURL = Set<[UInt8]>()
            let fromConfig = keepingFirstRemoteURL(carried, remotesWithURL: &remotesWithURL)
            let fromWorktree = keepingFirstRemoteURL(ownCarried, remotesWithURL: &remotesWithURL)
            carried = fromConfig.kept
            ownCarried = fromWorktree.kept
            content.dropped += fromConfig.dropped + fromWorktree.dropped
        }
        // Round 6h (review Y, Y6g-11; H3-D158's parity): an exempt repository's own keys of a `-`-named remote are not
        // carried either (`isDroppedDashNamedRemote`, the rule of every other source).
        let exempt = keepsRepositoryPrograms
            ? repository.filter { entry in
                guard isExemptByBothLists(entry.key) else { return false }
                guard let key = ProfileKey(entry.key) else { return true }
                return !isDroppedDashNamedRemote(key)
            }
            : []

        // The user's own system and global entries (3.6.5's provenance rule).
        let records = UserRecord.records(listing)
        // Round 6g (H3-D158): a `-`-named remote's keys from the user's files are dropped as from the repository's
        // (`isDroppedDashNamedRemote`); `promisor` and `partialclonefilter` reach their hard guard in `S/global`.
        let users = records.filter { $0.isUsers(location: location, trust: trust) }.map(\.entry).filter { entry in
            guard let key = ProfileKey(entry.key) else { return true }
            return !isDroppedDashNamedRemote(key)
        }
        // Round 6d (item 10b, honest-use review H2-3): the user's global config file itself dropped because it is
        // reached through a link into (or lies inside) an agent-writable root: told once per run.
        content.globalConfigIgnoredIn = ignoredGlobalConfig(records, trust: trust)
        // The user's own excludes and attributes files (round 4a item 3; round 6d, item 5, delta review 7 F1). git reads
        // the file the user's config names for the key and, when it names none, its default file under
        // `$XDG_CONFIG_HOME/git` or `~/.config/git` (`effectiveUserFile`), even with `GIT_CONFIG_GLOBAL` set. A file that
        // lies inside an agent-writable root (lexically or through a link: a dotfiles repository opened as a sandboxed
        // project) is the agent's to write, and with an excludes file it could make the app commit and push what the user
        // meant to keep out: it is not used and the staging verbs are unavailable (`usersExcludesInsideRoot`, M27). Either
        // way `S/global` names one file for each key explicitly (`userFileEntries`): the user's effective file when it
        // lies outside every root, else an empty file of the profile's own, so git never falls back to a default path
        // nobody checked (measured on 2.47.3: a configured value, even one naming an empty or missing file, replaces the
        // default). The path is stamped, so a link that appears there later refreshes `S`.
        // Round 6e (A2-7): a value this cannot place makes staging unavailable (M35), never a silent empty file; (A2-3) a
        // file that does not exist yet is decided on its deepest existing ancestor's resolved place.
        var userFileEntries: [HostGitKeyValue] = []
        var userFileInsideRoot = false
        var userFileUnplaceable: HostGitProfileFailure?
        for (keyName, defaultName, noneName) in Self.userFileKeys {
            content.copies[noneName] = Data()
            var value = ProfilePaths.join(profilePath, "info/" + noneName)
            switch effectiveUserFile(keyName, defaultName: defaultName, users: users) {
            case .none:
                break
            case .unplaceable:
                if userFileUnplaceable == nil { userFileUnplaceable = unplaceableFailure(keyName) }
            case .path(let effective):
                content.namedFiles.append(ProfileNamedStamp(path: effective, stamp: ProfileFileStamp.of(effective)))
                if isUsersFileInsideARoot(effective, trust: trust) {
                    userFileInsideRoot = true
                } else {
                    value = effective
                }
            }
            userFileEntries.append(HostGitKeyValue(key: keyName, value: value))
        }
        let userCarried = users.filter { entry in
            guard let key = ProfileKey(entry.key) else { return false }
            // Rendered once each, explicitly, by `userFileEntries` (round 6d, item 5).
            if key.normalized == "core.excludesfile" || key.normalized == "core.attributesfile" { return false }
            // `init.defaultObjectFormat` and `init.defaultRefFormat` go into the no-location file only.
            if key.section == "init" && (key.name == "defaultobjectformat" || key.name == "defaultrefformat") {
                return false
            }
            return HostGitProfileKeys.isCarried(entry.key)
        } + userFileEntries
        let userDrivers = users.filter { entry in
            guard let key = ProfileKey(entry.key) else { return false }
            return ProfileKeyGuard.isDriverDefinition(key) && !(key.section == "filter" && key.subsection == "lfs")
        }
        let userExempt = keepsRepositoryPrograms
            ? users.filter { isExemptByBothLists($0.key) && !HostGitProfileKeys.isCarried($0.key) } : []

        // The repository's own excludes and attributes files (3.12.2, chain 29; fifth review, S1). The value is the
        // agent's wherever the agent can write the repository's config, so it never chooses which of the user's files is
        // copied: the source is a file in the work tree, `<C>/info/exclude` or `<C>/info/attributes`, or the very file the
        // user's own configuration names for the key; anything else makes the staging verbs unavailable (M11b).
        var namedEntries: [HostGitKeyValue] = []
        let namedKeys = [("core.excludesfile", "excludes-repository"), ("core.attributesfile", "attributes-repository")]
        for (keyName, copyName) in namedKeys {
            guard let named = repositorySources.last(where: { ProfileKey($0.key)?.normalized == keyName }) else {
                continue
            }
            guard let value = named.value,
                  let expanded = ProfilePaths.expand(value, relativeTo: location.workTree ?? location.gitDirectory)
            else {
                content.stagingUnavailable = .excludesOutsideRepository
                continue
            }
            // Classified lexically: an agent-chosen path is never resolved through its links (only a file no agent can
            // reach, the user's, is `realpath`ed, in `readCopy`). Compared by bytes (round 6d).
            let source: CopySource?
            if let usersFile = usersOwnNamedFile(keyName, users: users, trust: trust),
               HostPathBytes.same(expanded, ProfilePaths.lexical(usersFile))
                || HostPathBytes.same(expanded, ProfilePaths.realPath(usersFile))
            {
                source = .outside(usersFile)
            } else if HostGitReadRepository.namedFileSource(expanded, location: location, trust: trust) == .copy {
                source = copySource(expanded, location: location, identity: identity, trust: trust)
            } else {
                source = nil
            }
            guard let source else {
                content.stagingUnavailable = .excludesOutsideRepository
                continue
            }
            switch readCopy(source, trust: trust, stamps: &content.namedFiles) {
            case .data(let data):
                content.copies[copyName] = data
                namedEntries.append(HostGitKeyValue(
                    key: keyName, value: ProfilePaths.join(profilePath, "info/" + copyName)))
            case .missing:
                // A missing file gives git no patterns, as it does in plain git.
                continue
            case .refused:
                content.stagingUnavailable = .excludesOutsideRepository
            }
        }
        // The user's own file inside a root wins over the repository's causes (round 6d, T4): it stops staging in every
        // project, and its text (M27) says which file to move. Round 6e (A2-7): an unplaceable spelling of the user's own
        // value (M35) wins over the repository's causes too, and yields to M27 (a file inside a root is the graver one).
        if let userFileUnplaceable { content.stagingUnavailable = userFileUnplaceable }
        if userFileInsideRoot { content.stagingUnavailable = .usersExcludesInsideRoot }
        // Round 6d (item 10a, honest-use review H1-1): whether git would run hooks here outside the app, by names and
        // modes only (never content), for the once-per-repository notice the builder posts after a build.
        content.hooksDetail = hooksDetail(
            location: location, identity: identity, repository: repositorySources, users: users)
        content.hooksSetting = hooksSetting(
            detail: content.hooksDetail, repository: repositorySources, users: users)
        // `<C>/info/exclude`, copied so a FIFO swapped in cannot block git, through C's checked descriptor with no link
        // followed below it; one that cannot be read is left out (the agent can empty it anyway).
        var ignored: [ProfileNamedStamp] = []
        if case .data(let exclude) = readCopy(
            .below(base: common, expected: identity.common, components: ["info", "exclude"]), trust: trust,
            stamps: &ignored)
        {
            content.copies["exclude"] = exclude
        }

        // Row g of 3.6.1: the markers go to the runner, never into `S/config` (H3-D75).
        content.requiredFilters = HostGitReadRepository.requiredFilterNames(
            repositorySources, lfsDefinedElsewhere: !userPrograms.lfsFilter.isEmpty)
        guard content.requiredFilters.count <= maxRequiredFilters else { throw HostGitProfileFailure.tooManyFilters }

        // Judged from the repository's entries before the drop: a governed location's profile never carries the
        // extension's value (`isPartialCloneExtension`), but the repository's own mark still counts.
        content.isPartialClone = (governed ? entriesBeforeTheDrop : carried).contains { entry in
            ProfileKey(entry.key)?.normalized == "extensions.partialclone" && !(entry.value ?? "").isEmpty
        }
        // M13 (unchanged by the pin): whether the repository's own promisor could be fetched from the way plain git would,
        // judged from the repository's entries BEFORE the pin rule dropped them (`entriesBeforeTheDrop`). A governed
        // location's lazy fetch goes to the pin (or nowhere), but a partial clone whose own promisor address plain git could
        // not fetch is still refused its work-tree writes up front, as it always was.
        if content.isPartialClone {
            content.partialCloneFetchMatchesPlainGit = partialCloneFetchMatches(
                repository: repositorySources, carried: governed ? entriesBeforeTheDrop : carried + ownCarried, user: userCarried)
        }

        do {
            let includes = worktreeConfig && !ownCarried.isEmpty
            content.configEntries = try ProfileText.configEntries(
                carried: carried + namedEntries, exemptEntries: exempt, isBare: location.workTree == nil,
                includesWorktreeKeys: includes)
            if includes {
                content.worktreeEntries = try ProfileText.worktreeEntries(ownCarried)
            }
            content.globalEntries = try ProfileText.globalEntries(
                carried: userCarried, userDrivers: userDrivers, lfsFilter: userPrograms.lfsFilter,
                exemptEntries: userExempt)
        } catch {
            throw HostGitProfileFailure.unwritableEntry
        }
        return content
    }

    /// `name` in `directory` (opened `O_NOFOLLOW` and compared with `expected`, the identity the location check took),
    /// read with no link followed, without blocking, as a regular file of at most 1 MiB; copied into an app-owned file in
    /// `P` and listed with `git config --file <copy> --null --list` from the empty working directory. A missing file is
    /// empty; any other failure, a folder swapped since the check among them, makes the profile unavailable (a missing
    /// `core.autocrlf` or object format would mis-write).
    private static func listRepositoryFile(
        _ name: String, in directory: String, expected: SessionFileOpen.Identity?, folder: ProfileDirectory,
        emptyDirectory: String, probe: @escaping @Sendable ([String], String) async throws -> String
    ) async throws -> [HostGitKeyValue] {
        let handle: Int32
        do {
            handle = try HostGitDescriptorFiles.openDirectory(directory, expected: expected)
        } catch {
            throw HostGitProfileFailure.unreadableConfig
        }
        let data: Data
        do {
            defer { HostGitDescriptorFiles.close(handle) }
            data = try HostGitDescriptorFiles.readRegularFile(named: name, in: handle, limit: configLimit)
        } catch let failure as SessionFileOpen.Failure where failure.isMissing {
            return []
        } catch {
            throw HostGitProfileFailure.unreadableConfig
        }
        if data.isEmpty { return [] }
        let copyName = ".read-\(UUID().uuidString)"
        defer { try? folder.remove(copyName) }
        do {
            try folder.writeNewFile(copyName, data)
        } catch {
            throw HostGitProfileFailure.buildFailed
        }
        let output: String
        do {
            output = try await probe(
                ["config", "--file", ProfilePaths.join(folder.path, copyName), "--null", "--list"], emptyDirectory)
        } catch {
            throw HostGitProfileFailure.unreadableConfig
        }
        return HostGitReadRepository.parseListing(Array(output.utf8))
    }

    /// Carried from a repository file: `isCarried` (on `carried`, not on `neverCarried`), not taken from the user's files
    /// only, not an `init.*` key (global only), not `core.bare` (written by the builder), and (round 6f, D-3) not a key of
    /// a remote whose name starts with `-`.
    private static func isCarriedFromRepository(_ entry: HostGitKeyValue) -> Bool {
        guard let key = ProfileKey(entry.key), HostGitProfileKeys.isCarried(entry.key) else { return false }
        if key.section == "init" || key.normalized == "core.bare" { return false }
        // Round 6f (D-3, the package's twin fix in h3-sdk-fix-6-r2): a remote whose name starts with `-` (round 6g:
        // the same rule for the user's files, `isDroppedDashNamedRemote`).
        if isDroppedDashNamedRemote(key) { return false }
        return !HostGitProfileKeys.userFilesOnly.contains {
            HostGitProfileKeys.matches($0, key: entry.key, caseInsensitiveSubsection: true)
        }
    }

    /// Round 6f (D-3), round 6g (H3-D158, the package's parity): git passes a remote's name to `fetch`, `push` and
    /// `remote` as an argument, so a name that starts with `-` would be an option there. By bytes. Every key of such a
    /// remote is dropped, from the repository's files (`isCarriedFromRepository`) and, since round 6g, from the user's
    /// system and global files too (`makeContent`'s `users`): no honest configuration names one. The profile works without
    /// that remote. Kept: `promisor` and `partialclonefilter`, which go on to their hard guard
    /// (`ProfileKeyGuard.refusedValue`, in every profile file) and make the profile unavailable, as before; dropping them
    /// would let a `-`-named promisor pass silently.
    private static func isDroppedDashNamedRemote(_ key: ProfileKey) -> Bool {
        guard key.section == "remote", let remote = key.subsection, remote.utf8.first == UInt8(ascii: "-") else {
            return false
        }
        return key.name != "promisor" && key.name != "partialclonefilter"
    }

    /// The origin pin rule (landing 1b): whether a key of the REPOSITORY's own files is one that says where a network call goes or which
    /// local refs it moves, and so is not carried for a location that is not exempt: every key of section `remote`
    /// (any subsection, and none: `remote.pushdefault`), promisor remotes included (S3: no repository address is carried,
    /// a promisor's `url` neither); `branch.<b>.remote`, `branch.<b>.merge`, `branch.<b>.pushremote`; `lfs.url` and
    /// `lfs.pushurl` (no subsection). By bytes: section and name are ASCII-folded as `ProfileKey` folds them, the
    /// subsection is compared as written.
    private static func isRoutingKeyFromRepository(_ entryKey: String) -> Bool {
        guard let key = ProfileKey(entryKey) else { return false }
        switch key.section {
        case "remote":
            // A `-`-named remote's `promisor` and `partialclonefilter` stay: they go on to their hard guard (the profile is
            // unavailable, M11), as before; dropping them here would let such a promisor pass silently.
            if let subsection = key.subsection, subsection.utf8.first == UInt8(ascii: "-"),
               key.name == "promisor" || key.name == "partialclonefilter"
            {
                return false
            }
            return true
        case "branch":
            return key.subsection != nil && (key.name == "remote" || key.name == "merge" || key.name == "pushremote")
        case "lfs":
            return key.subsection == nil && (key.name == "url" || key.name == "pushurl")
        default:
            return false
        }
    }

    /// A1: the repository's `extensions.partialclone`. git reads its VALUE as one more promisor remote (a URL works as that
    /// remote's name), and a lazy fetch that the first promisor cannot serve goes on to the next. So for a governed
    /// location the value never reaches `S`: the only promisor remote a governed location has is the runner's own
    /// `nucleic-pin`, supplied with a registered pin (`GitRunner.originPromisor`). `core.repositoryformatversion` stays;
    /// git (2.39 and later) treats a repository as partial by any `remote.<n>.promisor`, with or without the extension.
    private static func isPartialCloneExtension(_ entryKey: String) -> Bool {
        ProfileKey(entryKey)?.normalized == "extensions.partialclone"
    }

    /// S3: whether the repository MARKS itself a partial clone: a carried `extensions.partialclone` with a value (git's older
    /// mark) or any remote whose own `promisor` is true (the mark git 2.54 writes: the extension is absent there); and the
    /// filter spec of such a remote, only when it parses as one of git's (`validFilterSpec`), the remote the extension names
    /// first, then the others by name. Nothing else of the repository's promisor remote (its address above all) is
    /// ever used: the runner supplies a promisor remote of its own making for a pinned location.
    private static func partialCloneMark(in entries: [HostGitKeyValue]) -> (marked: Bool, filter: String?) {
        var named: [String] = []
        if let entry = entries.last(where: { ProfileKey($0.key)?.normalized == "extensions.partialclone" }),
           let value = entry.value, !value.isEmpty
        {
            named.append(value)
        }
        var truth: [String: Bool] = [:]
        var filters: [String: String] = [:]
        for entry in entries {
            guard let key = ProfileKey(entry.key), key.section == "remote", let remote = key.subsection else { continue }
            if key.name == "promisor" { truth[remote] = gitBoolean(entry.value) ?? false }
            if key.name == "partialclonefilter", let value = entry.value { filters[remote] = value }
        }
        let promisors = truth.filter { $0.value }.map(\.key).sorted()
        let marked = !named.isEmpty || !promisors.isEmpty
        for remote in named + promisors {
            if let spec = filters[remote], validFilterSpec(spec) { return (marked, spec) }
        }
        return (marked, nil)
    }

    /// S3: whether `spec` is one of git's object filter specs (`git help rev-list`, `--filter`): `blob:none`,
    /// `blob:limit=<n>[kmg]`, `tree:<depth>`, `object:type=<tag|commit|tree|blob>`, `sparse:oid=<hex object name>`, or
    /// `combine:` of those joined by `+`. Anything else (a path, a program, an option) is not one. Pure; ASCII only.
    static func validFilterSpec(_ spec: String) -> Bool {
        func simple(_ text: Substring) -> Bool {
            let digits: (Substring) -> Bool = { !$0.isEmpty && $0.count <= 12 && $0.allSatisfy { $0.isASCII && $0.isNumber } }
            if text == "blob:none" { return true }
            if text.hasPrefix("blob:limit=") {
                var number = text.dropFirst("blob:limit=".count)
                if let unit = number.last, "kKmMgG".contains(unit) { number = number.dropLast() }
                return digits(number)
            }
            if text.hasPrefix("tree:") { return digits(text.dropFirst("tree:".count)) }
            if text.hasPrefix("object:type=") {
                return ["tag", "commit", "tree", "blob"].contains(String(text.dropFirst("object:type=".count)))
            }
            if text.hasPrefix("sparse:oid=") {
                let oid = text.dropFirst("sparse:oid=".count)
                return (oid.count == 40 || oid.count == 64) && oid.allSatisfy { $0.isASCII && $0.isHexDigit }
            }
            return false
        }
        guard !spec.isEmpty, spec.utf8.count <= 300, spec.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else { return false }
        if spec.hasPrefix("combine:") {
            let parts = spec.dropFirst("combine:".count).split(separator: "+", omittingEmptySubsequences: false)
            return !parts.isEmpty && parts.count <= 8 && parts.allSatisfy(simple)
        }
        return simple(Substring(spec))
    }

    /// Round 6g (review RC, RC6f-6; H3-D145): `entries` with every `remote.<n>.url` after the first of its remote left out,
    /// remotes already in `remotesWithURL` counting as having had their first (it is updated). Remotes as git matches
    /// them: section and name ASCII-folded (`ProfileKey` lowercases them), the subsection by bytes. Order kept. Applies to a
    /// location the origin pin does not govern (landing 1b); a governed one carries no `remote.*` key at all.
    private static func keepingFirstRemoteURL(
        _ entries: [HostGitKeyValue], remotesWithURL: inout Set<[UInt8]>
    ) -> (kept: [HostGitKeyValue], dropped: Int) {
        var kept: [HostGitKeyValue] = []
        var dropped = 0
        for entry in entries {
            if let key = ProfileKey(entry.key), key.section == "remote", key.name == "url", let remote = key.subsection {
                guard remotesWithURL.insert(Array(remote.utf8)).inserted else {
                    dropped += 1
                    continue
                }
            }
            kept.append(entry)
        }
        return (kept, dropped)
    }

    /// The repository's own remotes as shown data, from the repository's files in git's order (`<C>/config` before
    /// `config.worktree`): per remote the first `url` and the last `pushurl`; at most 16 remotes (in order of first
    /// appearance), a `-`-named remote left out. The raw values are not kept: the shown forms hold no user-info, query or
    /// fragment, and `suggestable` holds the first address without its password (nil when that still cannot be pinned).
    private static func capturedRepositoryRemotes(_ sources: [HostGitKeyValue]) -> [HostGitRepositoryRemote] {
        var order: [String] = []
        var urls: [String: String] = [:]
        var pushURLs: [String: String] = [:]
        for entry in sources {
            guard let key = ProfileKey(entry.key), key.section == "remote", let remote = key.subsection,
                  key.name == "url" || key.name == "pushurl", let value = entry.value, !isDroppedDashNamedRemote(key)
            else { continue }
            if urls[remote] == nil, pushURLs[remote] == nil {
                guard order.count < 16 else { continue }
                order.append(remote)
            }
            if key.name == "url" {
                if urls[remote] == nil { urls[remote] = value }
            } else {
                pushURLs[remote] = value
            }
        }
        return order.compactMap { remote in
            guard let url = urls[remote] else { return nil }
            return HostGitRepositoryRemote(
                name: HostGitRefusal.shownName(remote), shownFetchURL: HostGitOriginPinRules.shownForm(url),
                shownPushURL: pushURLs[remote].map(HostGitOriginPinRules.shownForm),
                suggestable: HostGitOriginPinRules.withoutPassword(url),
                suggestProblem: HostGitOriginPinRules.problem(with: url), plainName: remote,
                dataAddress: url.utf8.allSatisfy { $0 >= 0x20 && $0 != 0x7F }
                    ? HostGitOriginPinRules.withoutSecrets(url) : nil)
        }
    }

    /// Keys the builder handles itself, so they are not counted as dropped.
    private static func isHandled(_ key: String) -> Bool {
        ["core.bare", "core.excludesfile", "core.attributesfile", "extensions.worktreeconfig"]
            .contains(ProfileKey(key)?.normalized ?? "")
    }

    /// 3.6.6's keys: on `exemptOnly` and on this file's own list (`ProfileKeyGuard.isExemptKey`: the ten, and round 6d's
    /// `http.*` family); the narrower of the two wins.
    private static func isExemptByBothLists(_ key: String) -> Bool {
        guard let parsed = ProfileKey(key), ProfileKeyGuard.isExemptKey(parsed) else { return false }
        return HostGitProfileKeys.exemptOnly.contains {
            HostGitProfileKeys.matches($0, key: key, caseInsensitiveSubsection: true)
        }
    }

    /// The two lock timeouts from a repository: kept when 0 to 5000 milliseconds, else the cap (a negative value means
    /// wait forever in git, and an unparseable one would stop git).
    private static func capped(_ entry: HostGitKeyValue) -> HostGitKeyValue {
        let normalized = ProfileKey(entry.key)?.normalized ?? ""
        guard normalized == "core.filesreflocktimeout" || normalized == "core.packedrefstimeout" else { return entry }
        let cap = HostGitProfileKeys.lockTimeoutCapMilliseconds
        if let value = entry.value, let milliseconds = gitInteger(value), milliseconds >= 0, milliseconds <= Int64(cap) {
            return entry
        }
        return HostGitKeyValue(key: entry.key, value: String(cap))
    }

    /// Round 6d (item 5): the file git reads for `keyName` (`core.excludesfile` or `core.attributesfile`) from the user's
    /// own files: the last configured value, expanded (`~/` with `HOME`), when the user's files set one (git uses it even
    /// when it is empty or names a missing file: then nil here, so `S/global` names the empty file, as git reads nothing);
    /// else git's default file (`HostGitReadRepository.defaultUserFile`).
    ///
    /// Round 6e (review A2, A2-7): a configured value this cannot place, written as `~<name>/…`, with git's `%(prefix)`,
    /// or as a relative path (git takes it from the call's working directory, the work tree), and a key with no value at
    /// all, is `.unplaceable`, no longer "no file": round 6d named an empty file for it, so the user's global ignores
    /// silently stopped applying and the app's staging would commit and push files they always ignore (`.env`). The
    /// builder makes staging unavailable for it (`usersExcludesFileForm`, `usersAttributesFileForm`, M35), with a text
    /// that names the setting. An EMPTY value is git's "no file" (`.none`); `~/…` and absolute paths are placed as before;
    /// an unset key keeps the default-path rule.
    static func effectiveUserFile(_ keyName: String, defaultName: String, users: [HostGitKeyValue]) -> UserFile {
        if let configured = users.last(where: { ProfileKey($0.key)?.normalized == keyName }) {
            guard let value = configured.value else { return .unplaceable }
            if value.isEmpty { return .none }
            return ProfilePaths.expand(value, relativeTo: nil).map { UserFile.path($0) } ?? UserFile.unplaceable
        }
        return HostGitReadRepository.defaultUserFile(
            defaultName, environment: HostGitReadRepository.userFileEnvironment).map { UserFile.path($0) } ?? UserFile.none
    }

    /// What `effectiveUserFile` found (round 6e).
    enum UserFile {
        /// git reads no file for the key: an empty configured value, or no default (no `HOME`).
        case none
        /// The absolute, lexical path git reads.
        case path(String)
        /// A configured value whose place this cannot tell: `~<name>/…`, `%(prefix)`, relative, or no value at all.
        case unplaceable
    }

    /// The staging failure an unplaceable value of `keyName` gives (round 6e, A2-7).
    static func unplaceableFailure(_ keyName: String) -> HostGitProfileFailure {
        keyName == "core.attributesfile" ? .usersAttributesFileForm : .usersExcludesFileForm
    }

    /// Round 6d (item 10b, honest-use review H2-3): when one of the user's global config files itself (`~/.gitconfig`,
    /// `$XDG_CONFIG_HOME/git/config` or `~/.config/git/config`) is listed with scope `global` and lies inside an
    /// agent-writable root, lexically or through its `realpath` (`UserRecord.isUsers` then drops every entry of it): the
    /// common directory of the recorded project whose folder holds it (the deepest), or "" when none is recorded. Nil when
    /// no such file is dropped. Paths compared by bytes.
    private static func ignoredGlobalConfig(_ records: [UserRecord], trust: HostGitTrustSnapshot) -> String? {
        let globalFiles = UserListingCache.userConfigFiles().compactMap(ProfilePaths.lexical)
        for record in records where record.scope == "global" {
            guard let path = record.originPath, let lexicalPath = ProfilePaths.lexical(path),
                  globalFiles.contains(where: { HostPathBytes.same($0, lexicalPath) })
            else { continue }
            let resolved = ProfilePaths.realPath(path).flatMap(ProfilePaths.lexical)
            guard trust.isInsideAgentWritableRoot(lexicalPath)
                || resolved.map({ trust.isInsideAgentWritableRoot($0) }) == true
            else { continue }
            let target = resolved ?? lexicalPath
            let enclosing = trust.recordedCommonDirectories
                .filter { common in
                    HostPathBytes.parent(common).map { HostPathBytes.isInside(target, root: $0) } == true
                }
                .max { $0.utf8.count < $1.utf8.count }
            return enclosing ?? ""
        }
        return nil
    }

    /// The `core.hooksPath` value behind `detail` (`repository`: the repository's own entry, "" for a hooks folder;
    /// `global`: the user's), nil when there is no detail. Read from the same entries `hooksDetail` read.
    private static func hooksSetting(
        detail: String?, repository: [HostGitKeyValue], users: [HostGitKeyValue]
    ) -> String? {
        func value(_ entries: [HostGitKeyValue]) -> String? {
            entries.last(where: { ProfileKey($0.key)?.normalized == "core.hookspath" })?.value
        }
        switch detail {
        case "repository": return value(repository) ?? ""
        case "global": return value(users) ?? ""
        default: return nil
        }
    }

    /// Round 6d (item 10a, honest-use review H1-1): `repository` when git outside the app would run a hook of this
    /// repository, `global` when it would run the user's global `core.hooksPath`, nil when neither. In git's order: a
    /// `core.hooksPath` in the repository's own config (husky, lefthook: a value, never read further) wins; else the
    /// user's own `core.hooksPath`; else `<C>/hooks` holds a hook: a link at `hooks` itself (a shared hooks folder, which
    /// the resolver accepts), or an entry not named `*.sample` that is a link or a regular file with an execute bit. Read
    /// through a descriptor of `C` checked against the location's identity and a descriptor of `hooks` opened without
    /// following a link: names and modes only (`fstatat`, no link followed), at most 512 entries, never a file's content.
    private static func hooksDetail(
        location: HostGitLocation, identity: HostGitLocationIdentity, repository: [HostGitKeyValue],
        users: [HostGitKeyValue]
    ) -> String? {
        func setsHooksPath(_ entries: [HostGitKeyValue]) -> Bool {
            guard let entry = entries.last(where: { ProfileKey($0.key)?.normalized == "core.hookspath" }) else {
                return false
            }
            return !(entry.value ?? "").isEmpty
        }
        if setsHooksPath(repository) { return "repository" }
        if setsHooksPath(users) { return "global" }
        #if os(Windows)
        return nil
        #else
        guard let common = try? HostGitDescriptorFiles.openDirectory(location.commonDirectory, expected: identity.common)
        else { return nil }
        defer { HostGitDescriptorFiles.close(common) }
        var info = stat()
        guard fstatat(common, "hooks", &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        switch info.st_mode & S_IFMT {
        case S_IFLNK: return "repository"
        case S_IFDIR: break
        default: return nil
        }
        guard let hooks = try? HostGitDescriptorFiles.openDirectory(named: "hooks", in: common) else { return nil }
        defer { HostGitDescriptorFiles.close(hooks) }
        let folder = ProfileDirectory(path: ProfilePaths.join(location.commonDirectory, "hooks"), handle: hooks)
        let sample = Array(".sample".utf8)
        for name in folder.names().prefix(512) where !Array(name.utf8).suffix(sample.count).elementsEqual(sample) {
            var entry = stat()
            guard fstatat(hooks, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            switch entry.st_mode & S_IFMT {
            case S_IFLNK: return "repository"
            case S_IFREG: if entry.st_mode & 0o111 != 0 { return "repository" }
            default: continue
            }
        }
        return nil
        #endif
    }

    /// Round 6d (item 10): the two once-only notices of a build, posted after `S` was written: hooks the app's git does
    /// not run (`hooksSkipped`, once per repository and run; verb `commit`, the call that would run them; round 6e,
    /// A2-8: its text no longer depends on the verb and says nothing was committed), and the user's
    /// global config ignored (`globalConfigIgnored`, once per run; the enclosing project's common directory when known).
    /// Posted through `HostGitNotices.post`, as every other notice of the runner and the index guard.
    private static func postOnceNotices(_ content: ProfileContent, location: HostGitLocation) {
        // Told once per repository and hooks setting, remembered across launches (`HostGitHooksNoticeMemory`).
        if let detail = content.hooksDetail,
           HostGitHooksNoticeMemory.shouldPost(
               commonDirectory: location.commonDirectory, workTree: location.workTree, detail: detail,
               setting: content.hooksSetting ?? "")
        {
            HostGitNotices.post(HostGitNotice(
                kind: .hooksSkipped, commonDirectory: location.commonDirectory, workTree: location.workTree,
                redactedKeys: [], verb: "commit", detail: detail))
        }
        if let enclosing = content.globalConfigIgnoredIn {
            HostGitNotices.post(HostGitNotice(
                kind: .globalConfigIgnored, commonDirectory: enclosing.isEmpty ? nil : enclosing, workTree: nil,
                redactedKeys: [], verb: "-", detail: nil))
        }
    }

    /// The user's own `core.excludesFile` or `core.attributesFile`: kept when it lies outside every agent-writable root.
    private static func isUsersOwnNamedFile(_ value: String?, trust: HostGitTrustSnapshot) -> Bool {
        guard let value, let expanded = ProfilePaths.expand(value, relativeTo: nil) else { return false }
        if trust.isInsideAgentWritableRoot(expanded) { return false }
        if let resolved = ProfilePaths.realPath(expanded), trust.isInsideAgentWritableRoot(resolved) { return false }
        return true
    }

    /// The user's effective file (`effectiveUserFile`'s absolute, lexical path) lies inside an agent-writable root,
    /// lexically or through its `realpath` (item 3 of round 4a).
    ///
    /// Round 6e (review A2, A2-3): for a file that does not exist yet, `realpath` fails, and round 6d decided on the path
    /// as written. A folder on the way that is a link INTO a root (`~/.config/git` -> a sandboxed dotfiles project) let
    /// the agent create the file during one call, which then read it. Now the deepest EXISTING ancestor is resolved
    /// (`realpath`) and the decision taken on that resolved place with the missing tail appended (the tail can only be
    /// created where the ancestor resolves to): inside a root, the rule "staging unavailable" applies as for an existing
    /// file. An ancestor that cannot be resolved (unreadable, not valid UTF-8) counts as inside (fail closed).
    static func isUsersFileInsideARoot(_ path: String, trust: HostGitTrustSnapshot) -> Bool {
        guard let expanded = ProfilePaths.lexical(path) else { return true }
        if trust.isInsideAgentWritableRoot(expanded) { return true }
        if let resolved = ProfilePaths.realPath(expanded) { return trust.isInsideAgentWritableRoot(resolved) }
        var tail: [String] = []
        var current = expanded
        while true {
            if userFileEntryExists(current) {
                guard let resolved = ProfilePaths.realPath(current) else { return true }
                if trust.isInsideAgentWritableRoot(resolved) { return true }
                let joined = tail.reversed().reduce(resolved) { ProfilePaths.join($0, $1) }
                return trust.isInsideAgentWritableRoot(joined)
            }
            guard let parent = HostPathBytes.parent(current) else { return true }
            tail.append(HostPathBytes.lastComponent(current))
            current = parent
        }
    }

    /// `lstat` succeeds for `path` (a dangling link included: it then has no `realpath` and counts as inside).
    private static func userFileEntryExists(_ path: String) -> Bool {
        #if os(Windows)
        return (try? FileManager.default.attributesOfItem(atPath: path)) != nil
        #else
        var info = stat()
        return HostPathBytes.withKernelPath(path) { lstat($0, &info) } == 0
        #endif
    }

    // MARK: The sources of the copies in `S/info` (fifth review, S1)

    /// Where a copy is read from.
    private enum CopySource {
        /// A file below `base` (the work tree or C, inside an agent-writable root): `base` opened by its checked identity,
        /// then every component opened relative to the one before with no link followed.
        case below(base: String, expected: SessionFileOpen.Identity?, components: [String])
        /// A file outside every agent-writable root (the user's): its `realpath`, re-checked against the roots, then
        /// opened with no link followed in its last component.
        case outside(String)
    }

    private enum CopyRead {
        case data(Data)
        case missing
        case refused
    }

    /// The user's own value of `keyName` (an entry from one of the user's files, as `UserRecord.isUsers` decides, never
    /// one whose origin is the repository), expanded; nil when the user names no such file outside the roots.
    private static func usersOwnNamedFile(
        _ keyName: String, users: [HostGitKeyValue], trust: HostGitTrustSnapshot
    ) -> String? {
        guard let entry = users.last(where: { ProfileKey($0.key)?.normalized == keyName }),
              isUsersOwnNamedFile(entry.value, trust: trust),
              let value = entry.value
        else { return nil }
        return ProfilePaths.expand(value, relativeTo: nil)
    }

    /// The source of a file `namedFileSource` accepts (`file` lexical): below the work tree or C when that folder lies
    /// inside an agent-writable root, else the user's file outside every root.
    /// Round 6d (item 12, review 10 S2-3): the prefix test and the cut are both by bytes (`HostPathBytes.components(of:
    /// below:)`), so the components are exactly the bytes below the base; before, the test compared clusters (and the two
    /// normal forms as equal) while the cut dropped bytes. A base that cannot be made lexical gives nil (refused).
    private static func copySource(
        _ file: String, location: HostGitLocation, identity: HostGitLocationIdentity, trust: HostGitTrustSnapshot
    ) -> CopySource? {
        if let workTree = location.workTree {
            guard let lexicalTree = ProfilePaths.lexical(workTree) else { return nil }
            if let parts = HostPathBytes.components(of: file, below: lexicalTree),
               trust.isInsideAgentWritableRoot(lexicalTree)
            {
                return .below(base: lexicalTree, expected: identity.workTree, components: parts)
            }
        }
        guard let common = ProfilePaths.lexical(location.commonDirectory) else { return nil }
        if let parts = HostPathBytes.components(of: file, below: common), trust.isInsideAgentWritableRoot(common) {
            return .below(base: common, expected: identity.common, components: parts)
        }
        return .outside(file)
    }

    /// Reads `source` as a regular file of at most 64 KiB without blocking (a FIFO is refused, never waited on); the
    /// path read is stamped into `stamps` before it is read, so a file that appears or changes refreshes `S`. A missing
    /// file, or a missing folder on the way, is `missing`; a link anywhere below the base, a special file, a file over the
    /// limit, a base whose identity changed, or an outside file that resolves into a root is `refused`.
    private static func readCopy(
        _ source: CopySource, trust: HostGitTrustSnapshot, stamps: inout [ProfileNamedStamp]
    ) -> CopyRead {
        switch source {
        case .below(let base, let expected, let components):
            guard let last = components.last else { return .refused }
            let path = components.reduce(base) { ProfilePaths.join($0, $1) }
            stamps.append(ProfileNamedStamp(path: path, stamp: ProfileFileStamp.of(path)))
            var handle: Int32
            do {
                handle = try HostGitDescriptorFiles.openDirectory(base, expected: expected)
            } catch {
                return .refused
            }
            defer { HostGitDescriptorFiles.close(handle) }
            for component in components.dropLast() {
                do {
                    let next = try HostGitDescriptorFiles.openDirectory(named: component, in: handle)
                    HostGitDescriptorFiles.close(handle)
                    handle = next
                } catch let failure as SessionFileOpen.Failure where failure.code == ENOENT {
                    return .missing
                } catch {
                    // A link (`ELOOP`, or `ENOTDIR` where `O_DIRECTORY` is checked first) or a file on the way.
                    return .refused
                }
            }
            do {
                return .data(try HostGitDescriptorFiles.readRegularFile(named: last, in: handle, limit: copyLimit))
            } catch let failure as SessionFileOpen.Failure where failure.isMissing {
                return .missing
            } catch {
                return .refused
            }
        case .outside(let path):
            let canonical = ProfilePaths.realPath(path) ?? path
            stamps.append(ProfileNamedStamp(path: canonical, stamp: ProfileFileStamp.of(canonical)))
            if trust.isInsideAgentWritableRoot(canonical) { return .refused }
            do {
                return .data(try SessionFileOpen.readRegularFile(canonical, limit: copyLimit))
            } catch let failure as SessionFileOpen.Failure where failure.isMissing {
                return .missing
            } catch {
                return .refused
            }
        }
    }

    // MARK: The repository format

    /// `carried`'s `core.repositoryformatversion` and `extensions.objectformat` as git reads them (V, git 2.47.3), first
    /// and once each, then the other entries in their order; and the object format git uses. git reads the last value of
    /// each key. With no version line git ignores `objectformat` and uses SHA-1, so the key is not rendered (rendering it
    /// would make `objectFormat(profile:)` refuse a repository git runs); a version git reads as 0 or 1 is rendered as `0`
    /// or `1` (`01` is 1). Where git itself dies (a version that is not 0 or 1 or has no value; an `objectformat` with
    /// version 0, with no value or naming no format git knows) the build fails with `unreadableConfig`.
    private static func repositoryFormat(
        _ carried: [HostGitKeyValue]
    ) throws -> (entries: [HostGitKeyValue], objectFormat: String) {
        let versionKey = "core.repositoryformatversion"
        let formatKey = "extensions.objectformat"
        let name: (HostGitKeyValue) -> String? = { ProfileKey($0.key)?.normalized }
        let rest = carried.filter { name($0) != versionKey && name($0) != formatKey }
        guard let version = carried.last(where: { name($0) == versionKey }) else {
            return (rest, HostGitObjectFormat.sha1.rawValue)
        }
        guard let text = version.value, let number = gitInteger(text), number == 0 || number == 1 else {
            throw HostGitProfileFailure.unreadableConfig
        }
        let head = HostGitKeyValue(key: versionKey, value: String(number))
        guard let format = carried.last(where: { name($0) == formatKey }) else {
            return ([head] + rest, HostGitObjectFormat.sha1.rawValue)
        }
        guard number == 1, let value = format.value, let known = HostGitObjectFormat(rawValue: value) else {
            throw HostGitProfileFailure.unreadableConfig
        }
        return ([head, HostGitKeyValue(key: formatKey, value: known.rawValue)] + rest, known.rawValue)
    }

    /// Section 3.12.4: false when a promisor's URL, after the carried `insteadOf` rewrites, is not https, ssh or http, or
    /// when the repository's config holds any `http.*` key.
    private static func partialCloneFetchMatches(
        repository: [HostGitKeyValue], carried: [HostGitKeyValue], user: [HostGitKeyValue]
    ) -> Bool {
        if repository.contains(where: { ProfileKey($0.key)?.section == "http" }) { return false }
        var promisors: [String] = []
        if let named = carried.last(where: { ProfileKey($0.key)?.normalized == "extensions.partialclone" })?.value {
            promisors.append(named)
        }
        for entry in carried {
            guard let key = ProfileKey(entry.key), key.section == "remote", key.name == "promisor",
                  let remote = key.subsection, gitBoolean(entry.value) == true,
                  !promisors.contains(where: { HostPathBytes.same($0, remote) })
            else { continue }
            promisors.append(remote)
        }
        var rewrites: [(base: String, prefix: String)] = []
        for entry in user + carried {
            guard let key = ProfileKey(entry.key), key.section == "url", key.name == "insteadof",
                  let base = key.subsection, let prefix = entry.value, !prefix.isEmpty
            else { continue }
            rewrites.append((base: base, prefix: prefix))
        }
        for remote in promisors {
            // The remote's subsection by bytes (round 6e, A2-2's sweep): git compares subsections byte for byte, while
            // Swift's `==` takes `\u{212A}x` (KELVIN SIGN) and `Kx` as one name, so the last of the two remotes' URLs
            // was checked whichever one git fetched from.
            let url = carried.last(where: { entry in
                guard let key = ProfileKey(entry.key) else { return false }
                return key.section == "remote" && HostPathBytes.same(key.subsection, remote) && key.name == "url"
            })?.value
            guard let url else { return false }
            // git's `insteadOf` is a byte prefix, the longest wins (round 6d, item 12: by bytes, as git compares).
            let urlBytes = Array(url.utf8)
            var rewritten = url
            let matching = rewrites.filter { urlBytes.starts(with: Array($0.prefix.utf8)) }
            if let rule = matching.max(by: { $0.prefix.utf8.count < $1.prefix.utf8.count }) {
                rewritten = rule.base + String(decoding: urlBytes.dropFirst(rule.prefix.utf8.count), as: UTF8.self)
            }
            guard isFetchableURL(rewritten) else { return false }
        }
        return true
    }

    /// By bytes (round 6d): the scheme compared in ASCII lower case, `://` and the scp-like colon found as bytes.
    private static func isFetchableURL(_ url: String) -> Bool {
        let bytes = Array(url.utf8)
        let lower = bytes.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }
        for scheme in ["https://", "http://", "ssh://", "git+ssh://", "ssh+git://"]
        where lower.starts(with: Array(scheme.utf8)) {
            return true
        }
        let separator = Array("://".utf8)
        if lower.count >= separator.count {
            for start in 0...(lower.count - separator.count)
            where lower[start..<(start + separator.count)].elementsEqual(separator) {
                return false
            }
        }
        // scp-like `[user@]host:path`: a colon before any slash.
        guard let colon = bytes.firstIndex(of: 0x3A) else { return false }
        let host = bytes[..<colon]
        return !host.isEmpty && !host.contains(HostPathBytes.slash)
    }

    /// git's boolean: a valueless entry is true.
    private static func gitBoolean(_ value: String?) -> Bool? {
        guard let value else { return true }
        switch value.lowercased() {
        case "true", "yes", "on": return true
        case "false", "no", "off", "": return false
        default: return gitInteger(value).map { $0 != 0 }
        }
    }

    /// git's integer: an optional sign, digits and an optional `k`, `m` or `g`.
    private static func gitInteger(_ value: String) -> Int64? {
        var text = Substring(value)
        var unit: Int64 = 1
        if let last = text.last?.lowercased() {
            switch last {
            case "k": unit = 1 << 10
            case "m": unit = 1 << 20
            case "g": unit = 1 << 30
            default: break
            }
            if unit != 1 { text = text.dropLast() }
        }
        guard let number = Int64(text) else { return nil }
        let (product, overflow) = number.multipliedReportingOverflow(by: unit)
        return overflow ? nil : product
    }

    // MARK: Build, join and refresh

    /// Into `P/.build-<UUID>`, read back, then renamed onto `S`. When the rename meets an existing `S`, another builder won:
    /// the sibling is removed and the existing `S` validated and used (`joined`).
    private static func build(
        _ content: ProfileContent, folder: ProfileDirectory, name: String, commonDirectory: String,
        commonIdentity: SessionFileOpen.Identity, emptyDirectory: String,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async throws -> String {
        let sibling = ".build-\(UUID().uuidString)"
        do {
            try folder.makeDirectory(sibling)
        } catch {
            throw HostGitProfileFailure.buildFailed
        }
        // The sibling is removed on every path that does not rename it into place.
        var renamed = false
        defer { if !renamed { try? folder.remove(sibling) } }

        try await fill(
            content, folder: folder, sibling: sibling, commonDirectory: commonDirectory, commonIdentity: commonIdentity,
            emptyDirectory: emptyDirectory, probe: probe)
        switch folder.rename(sibling, to: name) {
        case .done:
            renamed = true
            return "built"
        case .exists:
            try? folder.remove(sibling)
            guard profileState(in: folder, name: name, commonDirectory: commonDirectory) == .valid else {
                throw HostGitProfileFailure.buildFailed
            }
            try await refresh(
                content, folder: folder, name: name, commonDirectory: commonDirectory, commonIdentity: commonIdentity,
                emptyDirectory: emptyDirectory, probe: probe, repairsLinks: false)
            return "joined"
        case .failed:
            throw HostGitProfileFailure.buildFailed
        }
    }

    /// Every entry of 3.12.2's table into the sibling; each written config file listed back before the rename.
    private static func fill(
        _ content: ProfileContent, folder: ProfileDirectory, sibling: String, commonDirectory: String,
        commonIdentity: SessionFileOpen.Identity, emptyDirectory: String,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async throws {
        var files: [(name: String, entries: [HostGitKeyValue])] = [
            (name: "config", entries: content.configEntries), (name: "global", entries: content.globalEntries),
        ]
        if let worktree = content.worktreeEntries {
            files.append((name: HostGitReadRepository.worktreeKeysFileName, entries: worktree))
        }
        do {
            let directory = try folder.child(sibling)
            defer { directory.close() }
            for link in links {
                try directory.makeLink(link, target: ProfilePaths.join(commonDirectory, link))
            }
            try directory.makeDirectory("info")
            let info = try directory.child("info")
            defer { info.close() }
            for copyName in copyNames {
                if let data = content.copies[copyName] { try info.writeNewFile(copyName, data) }
            }
            for file in files {
                let text = try ProfileText.render(file.entries)
                try directory.writeNewFile(file.name, Data(text.utf8))
            }
        } catch let failure as HostGitProfileFailure {
            throw failure
        } catch {
            throw HostGitProfileFailure.buildFailed
        }
        ensureWorktreesDirectory(commonDirectory, expected: commonIdentity)
        let siblingPath = ProfilePaths.join(folder.path, sibling)
        for file in files {
            let path = ProfilePaths.join(siblingPath, file.name)
            guard await readBack(path, intended: file.entries, emptyDirectory: emptyDirectory, probe: probe) else {
                throw HostGitProfileFailure.unwritableEntry
            }
        }
    }

    /// `git worktree add` creates admin directories through `S/worktrees`, and git cannot create a directory through a
    /// dangling link: the real `<C>/worktrees` is made when absent (step 5a has checked `C`'s children), through a
    /// descriptor of `C` compared with the identity the location check took (fifth review, N5: a parent of `C` swapped
    /// since then opens another folder, which is left alone). An existing entry of any kind is left alone. Called on every
    /// call, the fast path included: git's own `worktree prune` removes the folder once it is empty while `S` stays fresh
    /// (the SDK's fix note, I1). Cost when the folder is there: one `lstat`; the descriptor, a second no-follow look
    /// relative to it and `mkdirat` (which never follows a final link) only when that `lstat` finds nothing.
    private static func ensureWorktreesDirectory(_ commonDirectory: String, expected: SessionFileOpen.Identity) {
        #if os(Windows)
        let path = ProfilePaths.join(commonDirectory, "worktrees")
        if !FileManager.default.fileExists(atPath: path) {
            try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        }
        #else
        var info = stat()
        // Only decides whether to look closer: what is created is decided relative to the checked descriptor below.
        if lstat(ProfilePaths.join(commonDirectory, "worktrees"), &info) == 0 { return }
        guard let common = try? HostGitDescriptorFiles.openDirectory(commonDirectory, expected: expected) else { return }
        defer { HostGitDescriptorFiles.close(common) }
        guard fstatat(common, "worktrees", &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { return }
        // 0777 under the umask, as git creates it.
        _ = mkdirat(common, "worktrees", 0o777)
        #endif
    }

    /// How old a scratch entry must be before `sweepLeftovers` removes it: each lives at most a few of the probe's
    /// 60-second calls (`.read-*`, `.verify-*` and `.replay-before-*` one listing, `.build-*` its read-backs).
    static let leftoverAge: TimeInterval = 600

    /// Scratch entries a crash left behind (delta review 5, N14): this builder's `P/.build-*`, `P/.read-*` and
    /// `P/.verify-*`, and the `S/.replay-before-*` copies older builds of the runner made (copies of `S/config` or
    /// `<C>/config`, which may hold URLs with credentials) in every `S` of `P`. Called with both halves of the
    /// repository's lock held (the in-process lock and `P/.lock`), so no call of this process, and none of another process
    /// running this build, has one in flight: the builder makes its own only on its slow path, which holds both. An older
    /// build of the app sharing the data root takes no `P/.lock`, so only an entry older than `leftoverAge` is removed.
    /// `P/.lock` itself is never touched (a dot name that is no scratch prefix). Data only: nothing here fails a call.
    static func sweepLeftovers(in folder: ProfileDirectory, now: Date = Date()) {
        let scratch = [".build-", ".read-", ".verify-"]
        for name in folder.names() {
            if scratch.contains(where: { name.hasPrefix($0) }) {
                if let age = folder.age(name, now: now), age > leftoverAge { try? folder.remove(name) }
                continue
            }
            guard !name.hasPrefix("."), folder.entry(name) == .directory, let profile = try? folder.child(name) else {
                continue
            }
            defer { profile.close() }
            for file in profile.names() where file.hasPrefix(".replay-before-") {
                if let age = profile.age(file, now: now), age > leftoverAge { try? profile.remove(file) }
            }
        }
    }

    /// The replay's copies a crash left in `<dataRoot>/host-git/replay` (the runner's fix note, 6(c)). They are written
    /// only by `HostGitProfile.applyReplay`'s steps: `<UUID>` (a copy of `<C>/config`, which may hold URLs with
    /// credentials) and git's own `<UUID>.lock` beside it during each `git config --file` step, both removed by `defer`.
    /// A kill or crash between the copy and that `defer` leaves them. The folder is shared by every repository and every
    /// app process, so no repository's lock covers it. The age decides instead: every step of a replay in flight rewrites
    /// the copy by rename (a fresh modification time), and each step is one probe call bounded at 60 seconds, so a copy
    /// in flight anywhere is far younger than `leftoverAge`. Only names of that shape are removed, each as an entry (a
    /// link is never followed). A `replay` that is itself a link is left alone. Data only: nothing here fails a call.
    static func sweepReplayCopies(hostGitRoot: String, now: Date = Date()) {
        guard let root = try? ProfileDirectory.open(hostGitRoot) else { return }
        defer { root.close() }
        guard root.entry("replay") == .directory, let replay = try? root.child("replay") else { return }
        defer { replay.close() }
        for name in replay.names() where isReplayCopyName(name) {
            if let age = replay.age(name, now: now), age > leftoverAge { try? replay.remove(name) }
        }
    }

    /// `<UUID>` as `UUID().uuidString` writes it, or that followed by `.lock`.
    private static func isReplayCopyName(_ name: String) -> Bool {
        let stem = name.hasSuffix(".lock") ? String(name.dropLast(".lock".count)) : name
        return stem.utf8.count == 36 && UUID(uuidString: stem)?.uuidString == stem
    }

    /// Rewrites only what differs, each file by git's lock protocol (3.12.2); the directory is never replaced. A link found
    /// replaced is rebuilt in place. Each config file is read back from a scratch copy in `P` before it is installed.
    private static func refresh(
        _ content: ProfileContent, folder: ProfileDirectory, name: String, commonDirectory: String,
        commonIdentity: SessionFileOpen.Identity, emptyDirectory: String,
        probe: @escaping @Sendable ([String], String) async throws -> String, repairsLinks: Bool
    ) async throws {
        let profile: ProfileDirectory
        do {
            profile = try folder.child(name)
        } catch {
            throw HostGitProfileFailure.buildFailed
        }
        defer { profile.close() }
        do {
            if repairsLinks {
                for link in links {
                    let target = ProfilePaths.join(commonDirectory, link)
                    guard profile.entry(link) != .link(target) else { continue }
                    try profile.remove(link)
                    try profile.makeLink(link, target: target)
                }
            }
            ensureWorktreesDirectory(commonDirectory, expected: commonIdentity)
            let info = try profile.childCreating("info")
            defer { info.close() }
            for copyName in copyNames {
                if let data = content.copies[copyName] {
                    if info.read(copyName, limit: copyLimit) != data { try info.replaceUnderLock(copyName, data) }
                } else {
                    try info.remove(copyName)
                }
            }
        } catch {
            throw HostGitProfileFailure.buildFailed
        }
        // The included file first, so `S/config` never names keys that are not there yet; removed last.
        if let worktree = content.worktreeEntries {
            try await replaceChecked(
                HostGitReadRepository.worktreeKeysFileName, entries: worktree, in: profile, scratch: folder,
                emptyDirectory: emptyDirectory, probe: probe)
        }
        try await replaceChecked(
            "global", entries: content.globalEntries, in: profile, scratch: folder, emptyDirectory: emptyDirectory,
            probe: probe)
        try await replaceChecked(
            "config", entries: content.configEntries, in: profile, scratch: folder, emptyDirectory: emptyDirectory,
            probe: probe)
        if content.worktreeEntries == nil {
            do {
                try profile.remove(HostGitReadRepository.worktreeKeysFileName)
            } catch {
                throw HostGitProfileFailure.buildFailed
            }
        }
    }

    /// `name` in `profile` set to the text of `entries` when it differs: the text is written to a scratch file in `P`,
    /// read back and removed, then installed under `<name>.lock`.
    private static func replaceChecked(
        _ name: String, entries: [HostGitKeyValue], in profile: ProfileDirectory, scratch: ProfileDirectory,
        emptyDirectory: String, probe: @escaping @Sendable ([String], String) async throws -> String
    ) async throws {
        let text = try ProfileText.render(entries)
        let data = Data(text.utf8)
        if profile.read(name, limit: profileFileLimit) == data { return }
        let scratchName = ".verify-\(UUID().uuidString)"
        defer { try? scratch.remove(scratchName) }
        do {
            try scratch.writeNewFile(scratchName, data)
        } catch {
            throw HostGitProfileFailure.buildFailed
        }
        let matches = await readBack(
            ProfilePaths.join(scratch.path, scratchName), intended: entries, emptyDirectory: emptyDirectory, probe: probe)
        guard matches else { throw HostGitProfileFailure.unwritableEntry }
        do {
            try profile.replaceUnderLock(name, data)
        } catch {
            throw HostGitProfileFailure.buildFailed
        }
    }

    /// The read-back of 3.12.2: `git config --file <path> --null --list` from the empty working directory equals the
    /// intended entries exactly.
    private static func readBack(
        _ path: String, intended: [HostGitKeyValue], emptyDirectory: String,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async -> Bool {
        guard let output = try? await probe(["config", "--file", path, "--null", "--list"], emptyDirectory) else {
            return false
        }
        return HostGitReadRepository.readBackMatches(
            listing: HostGitReadRepository.parseListing(Array(output.utf8)), intended: intended)
    }

    // MARK: The no-location file

    static func writeNoLocationGlobal(
        userPrograms: HostGitUserPrograms, trust: HostGitTrustSnapshot, dataRoot: URL,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async throws -> String {
        guard let dataPath = ProfilePaths.lexical(dataRoot.path) else { throw HostGitProfileFailure.buildFailed }
        let hostGitRoot = ProfilePaths.join(dataPath, "host-git")
        if ProfilePaths.isExposed(hostGitRoot, trust: trust) { throw HostGitProfileFailure.dataRootExposed }
        let emptyDirectory: String
        do {
            emptyDirectory = try HostGitExecutables.emptyWorkingDirectory()
        } catch {
            throw HostGitProfileFailure.buildFailed
        }
        // No repository: only the system and global scopes, and no conditional include by repository applies.
        let listing = try await UserListingCache.listing(cwd: emptyDirectory, cached: false, probe: probe)
        let users = UserRecord.records(listing).filter { $0.isUsers(location: nil, trust: trust) }.map(\.entry)
        // Round 6d (item 5): the user's excludes and attributes files named explicitly here too (a clone's checkout reads
        // the attributes file): the effective file when it lies outside every root, else an empty value, which git takes
        // as "no file" without falling back to its default (measured on 2.47.3).
        var userFileEntries: [HostGitKeyValue] = []
        // Round 6e: an unplaceable value (A2-7) gives the empty value here as before: a call with no repository stages
        // nothing (the staging gate applies to profiled calls).
        for (keyName, defaultName, _) in userFileKeys {
            var value = ""
            if case .path(let effective) = effectiveUserFile(keyName, defaultName: defaultName, users: users),
               !isUsersFileInsideARoot(effective, trust: trust)
            {
                value = effective
            }
            userFileEntries.append(HostGitKeyValue(key: keyName, value: value))
        }
        let carried = users.filter { entry in
            let normalized = ProfileKey(entry.key)?.normalized
            if normalized == "core.excludesfile" || normalized == "core.attributesfile" { return false }
            return HostGitProfileKeys.isCarried(entry.key)
        } + userFileEntries
        let entries: [HostGitKeyValue]
        let data: Data
        do {
            entries = try ProfileText.globalEntries(
                carried: carried, userDrivers: [], lfsFilter: userPrograms.lfsFilter, exemptEntries: [])
            let text = try ProfileText.render(entries)
            data = Data(text.utf8)
        } catch {
            throw HostGitProfileFailure.unwritableEntry
        }
        let path = ProfilePaths.join(hostGitRoot, "global")
        let root = try openHostGitRoot(hostGitRoot)
        defer { root.close() }
        // Unchanged since this process read it back: used as it is.
        if ProfileCache.shared.verifiedGlobal(path) == data, root.read("global", limit: profileFileLimit) == data {
            return path
        }
        let temporary = ".global-\(UUID().uuidString)"
        var installed = false
        defer { if !installed { try? root.remove(temporary) } }
        do {
            try root.writeNewFile(temporary, data)
        } catch {
            throw HostGitProfileFailure.buildFailed
        }
        guard await readBack(
            ProfilePaths.join(hostGitRoot, temporary), intended: entries, emptyDirectory: emptyDirectory, probe: probe)
        else { throw HostGitProfileFailure.unwritableEntry }
        // A file replaces a file atomically; the old `global` is never written in place.
        switch root.rename(temporary, to: "global") {
        case .done:
            installed = true
        case .exists, .failed:
            #if os(Windows)
            do {
                try FileManager.default.removeItem(atPath: path)
                try FileManager.default.moveItem(atPath: ProfilePaths.join(hostGitRoot, temporary), toPath: path)
                installed = true
            } catch {
                throw HostGitProfileFailure.buildFailed
            }
            #else
            throw HostGitProfileFailure.buildFailed
            #endif
        }
        ProfileCache.shared.storeVerifiedGlobal(path, data)
        return path
    }
}

extension HostGitReadRepository {
    /// Round 6g (decision a1, H3-D133 revised): the user's own system and global records for `location`, in the form of
    /// `git config --show-scope --show-origin -z --list`; inside agent-writable roots git never reads the repository's
    /// config includes for it. `cached`: through `UserListingCache`.
    ///
    /// - Outside every agent-writable root (`HostGitLocationResolver.appliesInsideRootChecks` false): the single listing
    ///   `config --show-scope --show-origin --includes -z --list` in the work tree (or the git directory), byte for byte as
    ///   before round 6g; the repository is the user's own, so git may read its includes.
    /// - Inside roots: two probe calls (`UserListingCache.scopedListing`), neither of which makes git open a file the
    ///   repository's config includes: A, the same listing in the app's empty folder (no repository), for its `system`
    ///   records; B, `config --global --includes --show-scope --show-origin -z --list` in the work tree, for its `global`
    ///   records (the user's `includeIf "gitdir:…"` and `"onbranch:…"` evaluated against this repository). Every probe
    ///   runs `git --no-pager` (`GitRunner.makeProbe`): without it, `config --list` reads the pager setting with the
    ///   repository's includes before `--global` takes effect.
    /// Both forms go through `probe` (the inert probe the builder's callers pass; never a profiled call of this repository).
    ///
    /// Round 6h: A is cached once for every work tree (review Y, Y6g-8), and the XDG global file's records are kept from A
    /// when B read only `~/.gitconfig` (Y-XDG; `UserListingCache.scopedListing`). Inside roots `<C>/config` and
    /// `<G>/config.worktree` larger than 1 MiB never reach B: the resolver refuses them first (Y6g-3 (a)).
    /// Known residuals (H3-D133, integration 6b fact M4): a user `includeIf "onbranch:…"` section makes B open the
    /// repository's config with its includes (a FIFO there holds B until the probe's bound); `--global` never matches an
    /// `includeIf "hasconfig:remote.*.url:…"` section against the repository's remotes (6b-M4), so such a section of the
    /// user's is not applied inside roots (an honest loss).
    static func userScopeListing(
        location: HostGitLocation, trust: HostGitTrustSnapshot, cached: Bool,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async throws -> [UInt8] {
        let cwd = location.workTree ?? location.gitDirectory
        guard HostGitLocationResolver.appliesInsideRootChecks(to: location, trust: trust) else {
            return try await UserListingCache.listing(cwd: cwd, cached: cached, probe: probe)
        }
        // The roots sorted by bytes and joined by NUL, built once per snapshot with its index (round 6h, wiring-C).
        let rootsKey = trust.rootIndex.rootsKey
        return try await UserListingCache.scopedListing(cwd: cwd, rootsKey: rootsKey, cached: cached, probe: probe)
    }
}

extension HostGitReadRepository {
    /// S3: whether `spec` is one of git's object filter specs (the check the profile builder applies to a repository's
    /// `partialclonefilter` before the runner passes it on).
    static func validFilterSpec(_ spec: String) -> Bool { ProfileBuilder.validFilterSpec(spec) }

    /// H3 landing 1b (the origin pin): the repository's own remotes at `root` as shown data, from the profile `readLocation`
    /// builds (or finds current) for that repository, exactly as a profiled call builds it. Empty when `root` is not a
    /// repository the resolver accepts, when a config replay a crashed call left is still pending (a build here would wipe
    /// what that replay is about to keep; the runner completes it first), or when the profile cannot be built. Never
    /// starts a profiled call: the builder's git reads go through the runner's inert probe.
    static func repositoryRemotes(root: String, trust: HostGitTrustSnapshot) async -> [HostGitRepositoryRemote] {
        guard case .success(let location) = HostGitLocationResolver.checkWorkTree(root, trust: trust) else { return [] }
        let dataRoot = NucleicPaths.dataRoot
        if HostGitReplayJournal.pending(commonDirectory: location.commonDirectory, dataRoot: dataRoot) != nil { return [] }
        let probe = await GitRunner().inertProbe(trust: trust)
        let programs = await HostGitUserProgramCache.shared.programs(location: location, trust: trust, probe: probe)
        switch await readLocation(
            for: location, userPrograms: programs, trust: trust,
            keepsRepositoryPrograms: trust.keepsRepositoryPrograms(commonDirectory: location.commonDirectory),
            dataRoot: dataRoot, probe: probe)
        {
        case .success(let built): return built.repositoryRemotes
        case .failure: return []
        }
    }
}
