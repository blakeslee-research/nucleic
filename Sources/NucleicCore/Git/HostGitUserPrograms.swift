import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The user-program snapshot of section 3.6.5, cached per location. The struct `HostGitUserPrograms` is in
/// `HostGitTypes.swift`.
///
/// Round 6f (integration 5a open item f): what the two user-file caches watch (stamp: size and modification time; a
/// missing file is a stamp too). Both read HOME and XDG from `HostGitReadRepository.userFileEnvironment`, so they watch
/// the same user files (E19: this cache read the process environment and missed a test's bound HOME).
///
/// | cache | key | watches | lifetime |
/// |---|---|---|---|
/// | `HostGitUserProgramCache` | git directory (bytes) | `~/.gitconfig`, `$XDG_CONFIG_HOME/git/config`, `<C>/config`, `<G>/config.worktree`, every origin file the listing named | 300 s |
/// | `UserListingCache` | working directory | the same two user files (same environment), every origin file the listing named | 300 s |
///
/// Neither watches a file a test names only through `GIT_CONFIG_GLOBAL` without binding HOME.
actor HostGitUserProgramCache {
    static let shared = HostGitUserProgramCache()
    static let lifetime: TimeInterval = 300
    static let maxHelpers = 8
    static let maxFilterEntries = 16

    /// Keyed by the git directory's bytes (round 6d: a `String` key would hand one repository's listing to another
    /// folder whose name is the other Unicode normal form of it).
    private var entries: [HostPathBytes.PathKey: HostGitUserProgramEntry] = [:]

    /// `probe(args, cwd)` runs git through the runner with the fixed pins only (section 3.6.5).
    ///
    /// Round 6g (decision a1, H3-D133 revised; review RC, RC6f-5): no include look any more. Outside every
    /// agent-writable root the probe is one call, as before (`config --show-scope --show-origin --includes -z
    /// --get-regexp <keyPattern>` in the work tree). Inside one (`HostGitLocationResolver.appliesInsideRootChecks`) git
    /// never opens a file the repository's config includes: the user's system and global records come from
    /// `HostGitReadRepository.userScopeListing` (a listing in the app's empty folder for the system scope, `config
    /// --global --includes` in the work tree for the global one; shared with the profile builder's cache), and the
    /// repository's own records from `config --no-includes --show-scope --show-origin -z --get-regexp <keyPattern>` in the
    /// work tree, of which only the `local` and `worktree` records are kept. The runner's probe adds `--no-pager` to
    /// every call (`GitRunner.makeProbe`): without it git reads the pager setting with the repository's includes. Any
    /// failure is the probe-failed result, as before.
    ///
    /// Round 6h (review Y, Y6g-5; H3-D168): the probe's calls are inert queries, so `HostGitHardening.prepare` runs them
    /// with the three trace2 targets at `0` whenever they have a location (a user's trace2 `configParams` made git read
    /// the repository's config WITH its includes before the verb, whatever `--no-includes` or `--global` said). Each of
    /// them resolves its location first (`makeProbe` → `HostGitLocationResolver.resolve`), so round 6h's size bound on
    /// `<C>/config` and `<G>/config.worktree` (Y6g-3 (a)) applies to them too; nothing here changes for it.
    func programs(
        location: HostGitLocation, trust: HostGitTrustSnapshot,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async -> HostGitUserPrograms {
        let key = HostPathBytes.PathKey(location.gitDirectory)
        if let entry = entries[key], Date().timeIntervalSince(entry.taken) < Self.lifetime,
           entry.stamps.allSatisfy({ HostGitUserProgramFiles.stamp($0.path) == $0.stamp }) {
            return Self.snapshot(from: entry.output, location: location, trust: trust)
        }
        let arguments = ["config", "--show-scope", "--show-origin", "--includes", "-z", "--get-regexp",
                         HostGitUserProgramFiles.keyPattern]
        let cwd = location.workTree ?? location.gitDirectory
        let inside = HostGitLocationResolver.appliesInsideRootChecks(to: location, trust: trust)
        let output: String
        do {
            #if DEBUG
            if Self.testFailProbe { throw HostGitUserProgramProbeFailure.testFailure }
            #endif
            if inside {
                output = try await Self.insideRootsListing(location: location, trust: trust, cwd: cwd, probe: probe)
            } else {
                output = try await probe(arguments, cwd)
            }
        } catch {
            // Not cached: the next call probes again. No helper, ssh command or signing value is passed meanwhile.
            // Round 6f (S2-3, H3-D126): the result says the probe failed, so `HostGitHardening.prepare` and the runner's
            // signing answer refuse commit-making calls rather than commit under settings nobody could read.
            entries[key] = nil
            var failed = HostGitUserPrograms.none
            failed.probeFailed = true
            let hash = HostGitNotices.repositoryHash(commonDirectory: location.commonDirectory)
            HostGitNotices.log("hostgit.userPrograms repo=\(hash) probe=failed", dedupeKey: "userPrograms.failed.\(hash)")
            return failed
        }
        // Deduplicated by bytes (round 6d): a `Set<String>` would watch only one of two files whose names are the two
        // normal forms of each other.
        var watched = Set(HostGitUserProgramFiles.userConfigFiles().map(HostPathBytes.PathKey.init))
        // Integration round 5a (E12): the repository's own two files are always watched, whether or not this listing
        // found a record in them, so a repository that gains (or loses) an LFS filter or a signing key in its own config
        // is seen by the next call, not up to `lifetime` later (a push right after `git lfs install --local` skipped
        // git-lfs). Their absence is a stamp too: a `config.worktree` that appears is a change.
        watched.insert(HostPathBytes.PathKey(location.commonDirectory + "/config"))
        watched.insert(HostPathBytes.PathKey(location.gitDirectory + "/config.worktree"))
        for record in HostGitUserProgramRecord.records(in: output) {
            if let path = record.originPath { watched.insert(HostPathBytes.PathKey(path)) }
        }
        entries[key] = HostGitUserProgramEntry(
            output: output, taken: Date(),
            stamps: watched.sorted().compactMap(\.string).map { (path: $0, stamp: HostGitUserProgramFiles.stamp($0)) })
        let programs = Self.snapshot(from: output, location: location, trust: trust)
        Self.logRefresh(programs, location: location)
        return programs
    }

    /// Pure: the snapshot from the probe's `-z` output (section 3.6.5).
    ///
    /// Round 6e (review A1, S2-2): a record of the `local` or `worktree` scope is used only when its origin, as the probe
    /// reports it (`--show-origin`: `file:<path>`), is the repository's own `config` (`<C>/config`, the common directory
    /// the resolver gave, which the probe passes git as `GIT_COMMON_DIR`) or `config.worktree` (`<G>/config.worktree`,
    /// `G` the git directory, passed as `GIT_DIR`), compared byte for byte; git prints them exactly so (2.47.3: `local|
    /// file:<GIT_COMMON_DIR>/config`, `worktree|file:<GIT_DIR>/config.worktree`, the spelling it was given, links not
    /// resolved). git lists the entries of a file a repository's config includes (`include.path`, `includeIf`) under the
    /// same scope (2.47.3: `local|file:<the included file>`); they are dropped. Before, for an exempt repository whose
    /// config includes a file an agent can write, that file's `commit.gpgsign` and `user.signingkey` reached `-S<key>`,
    /// although porcelain git under the profile never reads them (`include.**` is never carried). The probe needs no
    /// change: it already runs with `--show-origin`.
    ///
    /// Round 6f (S2-4, S2-5, RB-8): three more facts, from the user's own files only (scope `system` or `global`, origin a
    /// user file), never from the repository's: an `includeIf "hasconfig:…"` or `"onbranch:…"` section
    /// (`repositoryStateIncludes`), the last `user.email` (`userEmail`), and a filter driver other than `lfs` with a
    /// `clean`, `smudge` or `process` command (`otherFilterDrivers`). `kind(of:)` is unchanged for them (nil), so no
    /// other consumer sees these keys.
    ///
    /// Round 6g (review RB, RB6f-1; H3-D127 revised): `repositoryCommitterEmail`, the repository's own committer address
    /// from its own two files only (`local`/`worktree` records whose origin is `<C>/config` or `<G>/config.worktree`):
    /// the last `committer.email`, else the last `user.email`, as git's ident prefers them. For the M45 notice only; it
    /// never chooses a key.
    static func parse(zOutput: String, location: HostGitLocation, trust: HostGitTrustSnapshot) -> HostGitUserPrograms {
        var programs = HostGitUserPrograms.none
        let ownFiles = [
            HostPathBytes.PathKey(location.commonDirectory + "/config"),
            HostPathBytes.PathKey(location.gitDirectory + "/config.worktree"),
        ]
        var ownCommitterEmail: String?
        var ownUserEmail: String?
        for record in HostGitUserProgramRecord.records(in: zOutput) {
            let key = HostGitUserProgramRecord.normalized(record.key)
            let kind = HostGitUserProgramRecord.kind(of: key)
            if record.scope == "local" || record.scope == "worktree",
               let identity = HostGitUserProgramRecord.ownIdentity(of: key)
            {
                // Only the repository's own two files; a valueless entry is no address (git refuses it).
                guard let origin = record.originPath, ownFiles.contains(HostPathBytes.PathKey(origin)),
                      let value = record.value
                else { continue }
                switch identity {
                case .committer: ownCommitterEmail = value
                case .user: ownUserEmail = value
                }
                continue
            }
            if let fact = HostGitUserProgramRecord.fact(of: key) {
                guard record.scope == "system" || record.scope == "global",
                      isUserFile(record.originPath, location: location, trust: trust)
                else { continue }
                switch fact {
                case .repositoryStateInclude:
                    programs.repositoryStateIncludes = true
                case .email:
                    // Last value wins, as in git; a valueless entry is no address (git refuses it).
                    if let value = record.value { programs.userEmail = value }
                case .otherFilterDriver:
                    programs.otherFilterDrivers = true
                }
                continue
            }
            if record.scope == "local" || record.scope == "worktree" {
                // Only the repository's own two files; an included file's entries are not this repository's settings.
                guard let origin = record.originPath, ownFiles.contains(HostPathBytes.PathKey(origin)) else { continue }
                if kind == .lfs { programs.repositoryDefinesLFS = true }
                // Round 6d (H1-2): the repository's own signing keys, by NAME only (agent-written in a project agents
                // can change; `HostGitRepositorySigning`); the values only where git reads them anyway (exempt, 3.6.6).
                if kind == .signing {
                    programs.repositorySigning.names.insert(key)
                    if trust.keepsRepositoryPrograms(commonDirectory: location.commonDirectory) {
                        programs.repositorySigning.exemptEntries.append(HostGitKeyValue(key: record.key, value: record.value))
                    }
                }
                continue
            }
            guard kind != nil, record.scope == "system" || record.scope == "global" else { continue }
            guard isUserFile(record.originPath, location: location, trust: trust) else {
                programs.droppedEntries += 1
                continue
            }
            let entry = HostGitKeyValue(key: record.key, value: record.value)
            switch kind {
            case .helper:
                if programs.credentialHelpers.count < maxHelpers {
                    programs.credentialHelpers.append(entry)
                } else {
                    programs.truncated = true
                }
            case .ssh:
                // A valueless `core.sshCommand` is not a command; git itself refuses it.
                if let value = record.value { programs.sshCommand = value }
            case .signing:
                // Last value wins in git; keep one entry per key, in the order of its last occurrence.
                programs.signing.removeAll { HostGitUserProgramRecord.normalized($0.key) == key }
                programs.signing.append(entry)
            case .lfs:
                if programs.lfsFilter.count < maxFilterEntries {
                    programs.lfsFilter.append(entry)
                } else {
                    programs.truncated = true
                }
            case nil:
                break
            }
        }
        programs.repositoryCommitterEmail = ownCommitterEmail ?? ownUserEmail
        return programs
    }

    // MARK: Private

    /// Round 6g (decision a1, H3-D133 revised): the probe's output for a location inside an agent-writable root, in the
    /// single call's record format: the user's own `system` and `global` records (`HostGitReadRepository
    /// .userScopeListing`, byte for byte as git printed them; it throws `unreadableConfig` when they cannot be read),
    /// then the `local` and `worktree` records of `config --no-includes … --get-regexp <keyPattern>` in the work tree, in
    /// git's order. `parse` reads the same scopes and origins from it as from the single call; the records of a file the
    /// repository's config includes are not in it at all (git never opened that file).
    private static func insideRootsListing(
        location: HostGitLocation, trust: HostGitTrustSnapshot, cwd: String,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async throws -> String {
        let user = try await HostGitReadRepository.userScopeListing(
            location: location, trust: trust, cached: true, probe: probe)
        let own = try await probe(HostGitUserProgramFiles.ownRecordArguments, cwd)
        var output = String(decoding: user, as: UTF8.self)
        for record in HostGitUserProgramRecord.records(in: own) where record.scope == "local" || record.scope == "worktree" {
            output += record.serialized
        }
        return output
    }

    /// `parse`, after dropping the records whose origin file resolves (through a link) into an agent-writable root, the
    /// common directory or the work tree; `parse` itself compares paths lexically.
    private static func snapshot(from output: String, location: HostGitLocation, trust: HostGitTrustSnapshot)
        -> HostGitUserPrograms
    {
        var dropped = 0
        var kept = ""
        for record in HostGitUserProgramRecord.records(in: output) {
            let normalized = HostGitUserProgramRecord.normalized(record.key)
            // Round 6d (item 12): "resolves elsewhere" by bytes (`!=` on `String` takes the other normal form as equal).
            // Round 6f: the three facts `parse` reads (`fact(of:)`) are dropped the same way, so a user file linked into
            // a root never sets them; they are not counted in `droppedEntries` (no program is lost).
            if record.scope == "system" || record.scope == "global", let path = record.originPath,
               let resolved = HostGitUserProgramFiles.realPath(path), !HostPathBytes.same(resolved, path),
               HostGitUserProgramRecord.kind(of: normalized) != nil || HostGitUserProgramRecord.fact(of: normalized) != nil,
               !isUserFile(resolved, location: location, trust: trust) {
                if HostGitUserProgramRecord.kind(of: normalized) != nil { dropped += 1 }
                continue
            }
            kept += record.serialized
        }
        var programs = parse(zOutput: kept, location: location, trust: trust)
        programs.droppedEntries += dropped
        return programs
    }

    /// An origin file the user owns: absolute, outside every agent-writable root, the common directory and the work tree.
    /// Round 6d (item 12): made lexical and compared by bytes (`HostPathBytes`); a path that cannot be made lexical (a
    /// `..` above `/`, a NUL) is not the user's.
    private static func isUserFile(_ path: String?, location: HostGitLocation, trust: HostGitTrustSnapshot) -> Bool {
        guard let path, path.utf8.first == HostPathBytes.slash,
              let lexical = HostGitUserProgramFiles.standardized(path)
        else { return false }
        if trust.isInsideAgentWritableRoot(lexical) { return false }
        if HostGitUserProgramFiles.isInside(lexical, location.commonDirectory) { return false }
        if HostGitUserProgramFiles.isInside(lexical, location.gitDirectory) { return false }
        if let workTree = location.workTree, HostGitUserProgramFiles.isInside(lexical, workTree) { return false }
        return true
    }

    /// LOG12 (section 3.13). Counts and kinds only; never a value or a key's subsection.
    private static func logRefresh(_ programs: HostGitUserPrograms, location: HostGitLocation) {
        let ssh: String
        if ProcessInfo.processInfo.environment["GIT_SSH_COMMAND"] != nil {
            ssh = "env"
        } else if programs.sshCommand != nil {
            ssh = "global"
        } else {
            ssh = "default"
        }
        let lfs = !programs.lfsFilter.isEmpty ? "user" : (programs.repositoryDefinesLFS ? "local" : "none")
        let hash = HostGitNotices.repositoryHash(commonDirectory: location.commonDirectory)
        HostGitNotices.log(
            "hostgit.userPrograms repo=\(hash) helpers=\(programs.credentialHelpers.count) ssh=\(ssh) "
                + "gpg=\(programs.signing.count) lfs=\(lfs) truncated=\(programs.truncated) "
                + "dropped=\(programs.droppedEntries)",
            dedupeKey: nil)
    }
}

#if DEBUG
extension HostGitUserProgramCache {
    /// Tests only (round 6f, S2-3): when true, `programs` counts the probe as thrown (it is not started) and returns
    /// the probe-failed snapshot. Task-local; release builds compile none of it.
    @TaskLocal static var testFailProbe: Bool = false
}
#endif

// MARK: - Private helpers

private struct HostGitUserProgramEntry: Sendable {
    let output: String
    let taken: Date
    let stamps: [(path: String, stamp: HostGitUserProgramFiles.Stamp?)]
}

/// One record of `git config --show-scope --show-origin -z --get-regexp`: `<scope>\0<origin>\0<key>[\n<value>]\0`.
private struct HostGitUserProgramRecord {
    enum Kind { case helper, ssh, signing, lfs }

    let scope: String
    let origin: String
    let key: String
    let value: String?

    /// The path of a `file:` origin; nil for any other origin (a blob, standard input, the command line). By bytes
    /// (round 6d): `hasPrefix("file:")` compares clusters, and a path starting with a combining mark merged with the colon.
    var originPath: String? {
        let bytes = Array(origin.utf8)
        let scheme = Array("file:".utf8)
        guard bytes.starts(with: scheme) else { return nil }
        return String(decoding: bytes[scheme.count...], as: UTF8.self)
    }

    var serialized: String {
        "\(scope)\0\(origin)\0\(key)" + (value.map { "\n" + $0 } ?? "") + "\0"
    }

    static func records(in output: String) -> [HostGitUserProgramRecord] {
        let fields = output.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var result: [HostGitUserProgramRecord] = []
        var index = 0
        // A trailing incomplete record (the output cut short) is ignored.
        while index + 2 < fields.count {
            let keyAndValue = fields[index + 2]
            let key: String
            let value: String?
            if let newline = keyAndValue.firstIndex(of: "\n") {
                key = String(keyAndValue[..<newline])
                value = String(keyAndValue[keyAndValue.index(after: newline)...])
            } else {
                key = keyAndValue
                value = nil
            }
            result.append(HostGitUserProgramRecord(scope: fields[index], origin: fields[index + 1], key: key, value: value))
            index += 3
        }
        return result
    }

    /// Section and name lowercased; the subsection kept.
    /// Cut at the byte `.` (round 6d: a `Character` search missed a dot a combining mark follows); section and name are
    /// ASCII in any key git lists, lowered as ASCII.
    static func normalized(_ key: String) -> String {
        let bytes = Array(key.utf8)
        func lowered(_ part: ArraySlice<UInt8>) -> String {
            String(decoding: part.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }, as: UTF8.self)
        }
        guard let first = bytes.firstIndex(of: 0x2E), let last = bytes.lastIndex(of: 0x2E), first < last else {
            return lowered(bytes[...])
        }
        return lowered(bytes[..<first]) + String(decoding: bytes[first...last], as: UTF8.self)
            + lowered(bytes[(last + 1)...])
    }

    static func kind(of normalized: String) -> Kind? {
        // By bytes (round 6d): a subsection that starts with a combining mark merged with the dot, so `hasPrefix` missed
        // the helper (the user's helper was dropped, and a repository's was not counted).
        let bytes = Array(normalized.utf8)
        // `credential.helper` itself (17 bytes, the dot shared) and `credential.<url>.helper`.
        if bytes.starts(with: Array("credential.".utf8)), bytes.count >= "credential.helper".utf8.count,
           bytes.suffix(".helper".utf8.count).elementsEqual(".helper".utf8)
        {
            return .helper
        }
        switch normalized {
        case "core.sshcommand":
            return .ssh
        case "gpg.program", "gpg.ssh.defaultkeycommand", "gpg.format", "user.signingkey", "commit.gpgsign", "tag.gpgsign":
            return .signing
        case "filter.lfs.clean", "filter.lfs.smudge", "filter.lfs.process", "filter.lfs.required":
            return .lfs
        default:
            let parts = normalized.split(separator: ".", omittingEmptySubsequences: false)
            if parts.count == 3 && parts[0] == "gpg" && parts[2] == "program" { return .signing }   // gpg.<format>.program
            return nil
        }
    }

    /// Round 6f: the keys `parse` reads as facts rather than programs (never a `Kind`).
    enum Fact { case repositoryStateInclude, email, otherFilterDriver }

    /// By bytes on the normalized key (section and name lowered, the subsection as written):
    /// - `includeif.hasconfig:<…>.path` or `includeif.onbranch:<…>.path` (git's conditions are case-sensitive prefixes:
    ///   `include_condition` in `config.c`);
    /// - `user.email`;
    /// - `filter.<driver>.clean|smudge|process` with `<driver>` other than `lfs`, compared byte for byte (a subsection
    ///   is case-sensitive in git and in `.gitattributes`, so `filter.LFS.*` is another driver, which row d3's
    ///   `filter.lfs.*` pins do not replace). A driver name may hold dots: the subsection runs from the first to the
    ///   last dot.
    static func fact(of normalized: String) -> Fact? {
        let bytes = Array(normalized.utf8)
        if bytes.elementsEqual("user.email".utf8) { return .email }
        if bytes.suffix(".path".utf8.count).elementsEqual(".path".utf8),
           bytes.starts(with: Array("includeif.hasconfig:".utf8)) || bytes.starts(with: Array("includeif.onbranch:".utf8))
        {
            return .repositoryStateInclude
        }
        guard bytes.starts(with: Array("filter.".utf8)), let first = bytes.firstIndex(of: 0x2E),
              let last = bytes.lastIndex(of: 0x2E), first < last
        else { return nil }
        let name = bytes[(last + 1)...]
        guard name.elementsEqual("clean".utf8) || name.elementsEqual("smudge".utf8) || name.elementsEqual("process".utf8)
        else { return nil }
        let driver = bytes[(first + 1)..<last]
        return driver.elementsEqual("lfs".utf8) ? nil : .otherFilterDriver
    }

    /// Round 6g (review RB, RB6f-1): the keys of the repository's own committer address, read from its own two files
    /// for `repositoryCommitterEmail` (never a `Kind`, never a `Fact`).
    enum OwnIdentity { case committer, user }

    /// By bytes on the normalized key: `committer.email` or `user.email`.
    static func ownIdentity(of normalized: String) -> OwnIdentity? {
        let bytes = Array(normalized.utf8)
        if bytes.elementsEqual("committer.email".utf8) { return .committer }
        if bytes.elementsEqual("user.email".utf8) { return .user }
        return nil
    }
}

/// Round 6f: why the probe was not run (the result is the probe-failed snapshot, as for a probe that threw).
private enum HostGitUserProgramProbeFailure: Error {
    /// DEBUG: `HostGitUserProgramCache.testFailProbe`.
    case testFailure
}

private enum HostGitUserProgramFiles {
    /// The keys of 3.6.5, as git matches them (section and name lowercased). Round 6f: also `includeif.<cond>.path`
    /// (S2-4), `user.email` (S2-5) and every filter driver's `clean`, `smudge` and `process` (RB-8; `.+` because a
    /// driver's name may hold dots), which `parse` reads as facts (`HostGitUserProgramRecord.fact(of:)`). Round 6g
    /// (RB6f-1): also `committer.email`, which `parse` reads from the repository's own files only
    /// (`repositoryCommitterEmail`).
    static let keyPattern = "^(credential\\.(.*\\.)?helper|core\\.sshcommand|gpg\\.program|gpg\\.[^.]*\\.program|"
        + "gpg\\.ssh\\.defaultkeycommand|gpg\\.format|user\\.signingkey|commit\\.gpgsign|tag\\.gpgsign|"
        + "filter\\.lfs\\.(clean|smudge|process|required)|"
        + "includeif\\..*\\.path|user\\.email|committer\\.email|filter\\..+\\.(clean|smudge|process))$"

    /// Round 6g (decision a1, H3-D133 revised): the probe's call for the repository's own records inside an
    /// agent-writable root: no include is followed (`--no-includes`), so git opens the repository's own config files and
    /// nothing they name. Only its `local` and `worktree` records are used.
    static let ownRecordArguments = ["config", "--no-includes", "--show-scope", "--show-origin", "-z", "--get-regexp",
                                     HostGitUserProgramFiles.keyPattern]

    struct Stamp: Sendable, Equatable {
        let size: Int64
        let modified: TimeInterval
    }

    /// `~/.gitconfig` and `$XDG_CONFIG_HOME/git/config` (or `~/.config/git/config`): their change drops the cache.
    /// Round 6f (E(f)): HOME and XDG from `HostGitReadRepository.userFileEnvironment`, as `UserListingCache` reads them,
    /// so both caches watch the same files (the process's own environment in the app; a test's bound one in tests).
    static func userConfigFiles() -> [String] {
        let environment = HostGitReadRepository.userFileEnvironment
        let homeDirectory = Self.home(environment)
        let xdg = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? homeDirectory + "/.config"
        return [homeDirectory + "/.gitconfig", xdg + "/git/config"]
    }

    /// The HOME `userConfigFiles` uses.
    static func home(_ environment: [String: String] = HostGitReadRepository.userFileEnvironment) -> String {
        environment["HOME"] ?? NSHomeDirectory()
    }

    /// Size and modification time; nil for a missing file (so a file that appears changes the stamp).
    static func stamp(_ path: String) -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return Stamp(size: size, modified: modified)
    }

    static func realPath(_ path: String) -> String? {
        #if os(Windows)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        #else
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        // Not valid UTF-8: nil (round 6d), never a replacement character that names another file.
        return HostPathBytes.validUTF8(UnsafeBufferPointer(start: resolved, count: strlen(resolved)).map {
            UInt8(bitPattern: $0)
        })
        #endif
    }

    /// `HostPathBytes.lexical` (round 6d, item 12: cut at 0x2F, not at grapheme clusters); nil where it is (a `..` above
    /// `/`, a NUL), which `isUserFile` treats as "not the user's".
    static func standardized(_ path: String) -> String? {
        HostPathBytes.lexical(path)
    }

    /// Whole components by bytes (`HostPathBytes.isInside`); `root` made lexical first, and a root that cannot be is
    /// taken as holding the path (refuses).
    static func isInside(_ path: String, _ root: String) -> Bool {
        guard let root = standardized(root) else { return true }
        return HostPathBytes.isInside(path, root: root)
    }
}
