import Foundation
import HydrangeaProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
// os.Logger on Darwin; the stderr shim in Support/PortableLogging.swift elsewhere.
#if canImport(os)
import os
#endif

private let hostGitProfileLog = Logger(subsystem: "com.nucleic", category: "hostgit")

/// The SDK's app-owned profile (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, section 3.12.7).
package enum HostGitSDKProfile {
    /// The key the app's `searchEnvironmentAugmenter` adds; read only from the augmenter's output.
    package static let rootEnvironmentKey = "HYDRANGEA_HOSTGIT_PROFILE_ROOT"

    /// Identical to the app's `HostGitProfileKeys` lists (the parity test compares them). With `userFilesOnly`, the SDK,
    /// like the app, never carries the repository's own `http.**` or fsck keys; the SDK has no `exemptOnly` and needs no
    /// `irrelevant`.
    ///
    /// Section 3.12.2, in the matcher's notation. Not in any git page: `core.longpaths` (Git for Windows),
    /// `credential.*.username`, `submodule.*.path` (a `.gitmodules` key), and git-lfs-config(5)'s `lfs.url`, `lfs.pushurl`,
    /// `remote.*.lfsurl`, `remote.*.lfspushurl`. `init.*` matter only to `init` and `clone`, which have no location.
    package static let carried: [String] = [
        // Repository format. Any other `extensions.*` key makes the profile unavailable. Two are carried by value as well
        // as by name (the app's r1r6 fix 2): `refstorage` only as exactly `files` (h3-sdk-fix-4-p2, review 6 R6-1:
        // `reftable` is refused with its own refusal, any other value, git 2.56's `<format>://<path>` included, makes
        // the profile unavailable), `partialclone` only with a value that does not start with `-` (git passes it to
        // `fetch` as an argument); never dropped.
        "core.repositoryformatversion", "extensions.objectformat", "extensions.compatobjectformat",
        "extensions.refstorage", "extensions.partialclone", "extensions.preciousobjects",
        "extensions.relativeworktrees", "extensions.noop",
        // Content conversion. `core.protecthfs` and `core.protectntfs` left this list in h3-sdk-fix-4-p2 (never carried:
        // git's defaults, on, apply).
        "core.autocrlf", "core.eol", "core.safecrlf", "core.checkroundtripencoding", "core.filemode", "core.symlinks",
        "core.ignorecase", "core.precomposeunicode", "core.longpaths",
        "core.bigfilethreshold", "core.quotepath", "core.whitespace", "core.commentchar", "core.commentstring",
        "i18n.commitencoding", "i18n.logoutputencoding",
        // Index and stat data.
        "core.checkstat", "core.trustctime", "core.ignorestat", "core.untrackedcache",
        "core.sparsecheckout", "core.sparsecheckoutcone", "index.version", "index.skiphash", "index.sparse",
        "index.maxpathlen", "feature.manyfiles", "sparse.expectfilesoutsideofpatterns",
        // Storage (the two lock timeouts are capped when they come from the repository).
        "core.compression", "core.loosecompression", "pack.compression", "core.sharedrepository", "core.createobject",
        "core.fsync", "core.fsyncmethod", "core.logallrefupdates", "core.filesreflocktimeout", "core.packedrefstimeout",
        "core.warnambiguousrefs", "core.abbrev",
        // Identity and messages.
        "user.name", "user.email", "user.useconfigonly", "author.name", "author.email", "committer.name",
        "committer.email", "commit.cleanup", "init.defaultbranch",
        // Branches and remotes. `remote.*.promisor` and `remote.*.partialclonefilter` never for a remote whose name
        // starts with `-` (the guard: git passes a promisor's name to `fetch`).
        "branch.*.remote", "branch.*.merge", "branch.*.pushremote", "branch.*.rebase", "branch.autosetupmerge",
        "branch.autosetuprebase", "remote.*.url", "remote.*.pushurl", "remote.*.fetch", "remote.*.push",
        "remote.*.tagopt", "remote.*.prune", "remote.*.prunetags", "remote.*.mirror", "remote.*.promisor",
        "remote.*.partialclonefilter", "remote.*.skipdefaultupdate", "remote.*.lfsurl", "remote.*.lfspushurl",
        "remote.pushdefault", "url.*.insteadof", "url.*.pushinsteadof", "lfs.url", "lfs.pushurl", "push.default",
        "push.autosetupremote", "push.followtags", "pull.rebase", "pull.ff", "fetch.prune", "fetch.prunetags",
        "checkout.defaultremote", "checkout.guess", "credential.username",
        "credential.*.username", "credential.usehttppath", "submodule.*.url", "submodule.*.path",
        "submodule.*.branch", "submodule.*.active",
        // Merging and output (H3-D79; `rerere.*` left this list in h3-sdk-fix-4-p2: pinned off, a21).
        "merge.ff", "merge.conflictstyle", "merge.renames", "merge.renamelimit", "merge.directoryrenames", "merge.log",
        "merge.branchdesc", "merge.defaulttoupstream", "merge.suppressdest", "merge.verbosity", "rebase.autosquash",
        "rebase.updaterefs", "rebase.missingcommitscheck",
        "diff.renames", "diff.renamelimit", "diff.algorithm", "diff.noprefix", "diff.mnemonicprefix", "diff.relative",
        "diff.context", "diff.interhunkcontext", "diff.indentheuristic", "diff.suppressblankempty", "status.renames",
        "status.renamelimit", "status.showuntrackedfiles",
        // Network data, from the user's system and global files only (`userFilesOnly`, H3-D94).
        "http.**", "protocol.version", "transfer.fsckobjects", "fetch.fsckobjects", "fetch.fsck.*",
        // Honest-result keys (H3-D92).
        "attr.tree", "branch.*.description", "core.usereplacerefs", "transfer.credentialsinurl", "submodule.active",
        "add.ignoreerrors", "merge.renormalize", "core.hidedotfiles", "init.defaultobjectformat",
        "init.defaultrefformat",
    ]
    /// Section 3.12.2. `lfs.extension.**`, `lfs.customtransfer.**` and `lfs.standalonetransferagent` come from
    /// git-lfs-config(5). The one overlap with `carried` is `fetch.fsck.skiplist` (a file), which this list wins.
    package static let neverCarried: [String] = [
        "core.fsmonitor", "core.hookspath", "core.editor", "core.pager", "core.askpass", "core.sshcommand",
        "core.gitproxy", "core.alternaterefscommand", "core.worktree", "hook.**", "filter.**", "merge.*.driver",
        "diff.external", "diff.*.textconv", "diff.*.command", "gpg.**", "credential.helper", "credential.*.helper",
        "sequence.editor", "trailer.**", "alias.**", "uploadpack.**", "receive.**", "remote.*.uploadpack",
        "remote.*.receivepack", "remote.*.vcs", "submodule.*.update", "submodule.*.ignore", "lfs.extension.**",
        "lfs.customtransfer.**", "lfs.standalonetransferagent", "pull.twohead", "pull.octopus", "branch.*.mergeoptions",
        "worktree.userelativepaths", "include.**", "includeif.**", "extensions.worktreeconfig", "core.excludesfile",
        "core.attributesfile",
        // Completed by step 0b (S0-14): programs.
        "gc.recentobjectshook", "interactive.difffilter", "imap.tunnel", "sendemail.smtpserver", "sendemail.cccmd",
        "sendemail.tocmd", "sendemail.headercmd", "pager.*", "browser.*.cmd", "browser.*.path", "web.browser",
        "man.*.cmd", "man.*.path", "man.viewer", "difftool.*.cmd", "difftool.*.path", "mergetool.*.cmd",
        "mergetool.*.path", "guitool.*.cmd", "instaweb.httpd", "instaweb.modulepath", "diff.tool", "diff.guitool",
        "merge.tool", "merge.guitool", "ssh.variant", "core.fsmonitorhookversion",
        // Files.
        "commit.template", "mailmap.file", "mailmap.blob", "blame.ignorerevsfile", "diff.orderfile", "fsck.skiplist",
        "fetch.fsck.skiplist", "init.templatedir", "sendemail.aliasesfile", "sendemail.smtpsslcertpath",
        "fsmonitor.socketdir",
        // Transport (H3-D93) and the signing switch.
        "remote.*.proxy", "remote.*.proxyauthmethod", "protocol.allow", "protocol.*.allow", "fetch.bundleuri",
        "transfer.bundleuri", "promisor.acceptfromserver", "promisor.acceptfromserverurl", "bundle.**", "push.gpgsign",
        // R6: the signing keys and switches of rows d1 and d2 (the app carries them only for an exempt location).
        "user.signingkey", "commit.gpgsign", "tag.gpgsign",
        // R6, against the 2.56.1 fixture: keys of `irrelevant` groups that name a program, a file or a directory.
        "sendemail.*.*", "format.outputdirectory", "format.signaturefile", "gitcvs.dbname", "gitcvs.dbdriver",
        "gitcvs.logfile", "help.browser", "help.htmlpath", "instaweb.browser",
        // Fourth review, SF1 (the app's group, review SF3): how git reads the index. A thread count above 1 makes git
        // look for `EOIE` and `IEOT` and load blocks at offsets they name; the two `record` switches decide whether git
        // writes those blocks. Never from the repository or the user's files, whatever a wider carried pattern matches.
        "index.threads", "index.recordoffsettable", "index.recordendofindexentries",
        // Round 4b, delta review 2 D6: with it a fetch writes commit-graph files below `objects/info/commit-graphs`, where a
        // planted link sends them outside the repository (the runner pins `fetch.writeCommitGraph=false`).
        "fetch.writecommitgraph",
        // Round 5a, plan 3.14, H3-D66: with it git writes `<GIT_DIR>/sharedindex.<hash>` into the repository's own git
        // directory even for a copy of the index (the runner pins `core.splitIndex=false`); the two `splitindex.*` tuning
        // keys mean nothing without it.
        "core.splitindex", "splitindex.maxpercentchange", "splitindex.sharedindexexpire",
        // h3-sdk-fix-4-p2 (review 6 R6-2, the app's a21): git records and replays resolutions whenever `rr-cache/` exists
        // and writes through a link inside it; the runner pins `rerere.enabled=false`, and no `rerere.*` key reaches a
        // profile.
        "rerere.enabled", "rerere.autoupdate",
        // h3-sdk-fix-4-p2 (decision 5): git refuses `.git`-like names in trees and paths by these two; from the
        // repository's config an agent could switch them off. Never carried, so git's defaults (on) apply.
        "core.protecthfs", "core.protectntfs",
    ]
    package static let userFilesOnly: [String] = [
        "http.**", "protocol.version", "transfer.fsckobjects", "fetch.fsckobjects", "fetch.fsck.*",
    ]
    /// As the app's (no `version`), less `config`, which stays inert here: its read forms get `--no-includes` and
    /// `--no-pager` (h3-sdk-fix-5-q2 item 5, h3-sdk-fix-7); one asking for `--includes` runs under the profile
    /// (`HostGitHardening.isInertQuery`), and a read without the profile is bounded by the runner's cap
    /// (`HostGitHardening.unprofiledReadTimeout`; killed at it, `HostGitSDKRefusal.readTimedOut`).
    /// h3-sdk-int-3 (the supervisor's decision; the app's round 6e item 1 (D)): `remote` is NOT inert. Its read forms
    /// (`remote`, `-v`, `get-url`) follow the repository's `include.path` when run as plain git, and `remote` has no
    /// `--no-includes`; under the profile, whose rendered config never holds a repository's includes, they see only the
    /// repository's own remotes.
    package static let inertQueryVerbs: [String] = ["rev-parse", "config", "worktree list"]
    /// Identical to the app's `HostGitHardening.inertRevParseArguments` and `stagingVerbs`.
    package static let inertRevParseArguments: [String] = [
        "--git-dir", "--git-common-dir", "--absolute-git-dir", "--show-toplevel", "--show-prefix", "--show-cdup",
        "--show-object-format", "--git-path", "--is-inside-work-tree", "--is-inside-git-dir", "--is-bare-repository",
        "--is-shallow-repository", "--path-format", "--local-env-vars", "--shared-index-path",
    ]
    package static let stagingVerbs: [String] = [
        "add", "commit", "stash", "checkout", "switch", "restore", "reset", "merge", "rebase", "cherry-pick", "revert",
        "am", "apply --index", "read-tree -u", "worktree add", "rm", "mv", "update-index --add",
    ]

    /// The root: the augmenter's value when present (empty means refuse); else
    /// `<NSTemporaryDirectory()>/hydrangea-host-git-<uid>`, mode 0700, owner checked. Nil when no usable root exists.
    ///
    /// The augmenter's root is owner-checked the same way and made 0700 when it is the process user's. The result is
    /// canonical (`realpath`), so the paths git writes through `S` (which git resolves) match the ones built here.
    package static func root(augmentedSearchEnvironment: [String: String]?) -> String? {
        if let value = augmentedSearchEnvironment?[rootEnvironmentKey] {
            guard !value.isEmpty, SDKPaths.isAbsolute(value) else { return nil }
            return SDKPaths.usableRoot(value)
        }
        #if os(Windows)
        let name = "hydrangea-host-git"
        #else
        let name = "hydrangea-host-git-\(getuid())"
        #endif
        return SDKPaths.usableRoot((NSTemporaryDirectory() as NSString).appendingPathComponent(name))
    }

    /// The SDK's builder: builds or refreshes the `S` of `gitDirectory` under `root`, with the same layout as the app's
    /// (3.12.2): `HEAD` a link, step 5a before every build, escaped and read-back `config`, `config.worktree-carried`,
    /// valueless entries as bare names, `core.bare = true` when `isBare`, the refresh protocol and the sweep. The name is
    /// the one `listedAdminDirectoryName` gives and the path is `profilePath`'s. The result carries the required filter
    /// names for row g.
    package static func profileDirectory(
        commonDirectory: String, gitDirectory: String, isBare: Bool, root: String, gitExecutable: String
    ) async -> Result<(directory: String, requiredFilters: [String]), HostGitSDKRefusal> {
        await builtProfile(
            commonDirectory: commonDirectory, gitDirectory: gitDirectory, isBare: isBare, root: root,
            gitExecutable: gitExecutable
        ).map { (directory: $0.directory, requiredFilters: $0.requiredFilters) }
    }

    /// `profileDirectory`'s result with the flag of 3.12.2 that makes the staging verbs unavailable (a repository's own
    /// excludes or attributes file that cannot be copied); reads keep running. The SDK runner calls this one.
    ///
    /// `workTree` is the work tree the runner's location check found (review SF1): the only source of the work tree the
    /// copy rule and the user-origin exclusion use; never read again from an agent-written `gitdir`. Nil (the frozen
    /// `profileDirectory`): the main work tree for a non-bare main checkout, else none.
    static func builtProfile(
        commonDirectory: String, gitDirectory: String, isBare: Bool, root: String, gitExecutable: String,
        workTree: String? = nil
    ) async -> Result<(directory: String, requiredFilters: [String], stagingUnavailable: Bool), HostGitSDKRefusal> {
        #if DEBUG
        let carriesFilters = HostGitHardening.testCarriesRepositoryFilters
        #else
        let carriesFilters = false
        #endif
        let common = SDKPaths.lexical(commonDirectory)
        let request = BuildRequest(
            common: common, gitDirectory: SDKPaths.lexical(gitDirectory), isBare: isBare,
            root: SDKPaths.lexical(root), git: gitExecutable, carriesFilters: carriesFilters,
            workTree: workTree.map { SDKPaths.lexical($0) })
        let outcome = await SDKBuildGate.shared.run(repositoryKey(common)) {
            await build(request)
        }
        if let directory = outcome.directory {
            return .success((
                directory: directory, requiredFilters: outcome.requiredFilters,
                stagingUnavailable: outcome.stagingUnavailable))
        }
        return .failure(outcome.refusal ?? .profileUnavailable)
    }

    /// Pure: the app's `HostGitProfile.profileDirectory(commonDirectory:adminDirectoryName:dataRoot:)` under `root`.
    package static func profilePath(commonDirectory: String, adminDirectoryName: String?, root: String) -> String {
        let folder = (root as NSString).appendingPathComponent(repositoryKey(SDKPaths.lexical(commonDirectory)))
        return (folder as NSString).appendingPathComponent(profileName(adminDirectoryName))
    }

    /// Impure: nil when `gitDirectory == commonDirectory`; else the name of the entry of `<commonDirectory>/worktrees`,
    /// listed through a descriptor, whose identity equals the `lstat` of `gitDirectory`; `.profileUnavailable` when none
    /// has it.
    package static func listedAdminDirectoryName(commonDirectory: String, gitDirectory: String)
        -> Result<String?, HostGitSDKRefusal>
    {
        let common = SDKPaths.lexical(commonDirectory)
        let own = SDKPaths.lexical(gitDirectory)
        if SDKPaths.same(common, own) { return .success(nil) }
        guard let wanted = SDKPaths.identity(atPath: own), let commonDir = SDKDir.at(common) else {
            return .failure(.profileUnavailable)
        }
        defer { commonDir.release() }
        guard let worktrees = commonDir.child("worktrees") else { return .failure(.profileUnavailable) }
        defer { worktrees.release() }
        guard let names = worktrees.names() else { return .failure(.profileUnavailable) }
        for name in names.sorted()
        where worktrees.kind(of: name) == .directory && worktrees.identity(of: name) == wanted {
            return .success(name)
        }
        return .failure(.profileUnavailable)
    }

    /// Removes the `S` of `<C>/worktrees/<adminDirectoryName>` under `root`; `adminDirectoryName` is a listed name.
    package static func removeProfile(commonDirectory: String, adminDirectoryName: String, root: String) {
        guard let rootDir = SDKDir.at(SDKPaths.lexical(root)) else { return }
        defer { rootDir.release() }
        guard let folder = rootDir.child(repositoryKey(SDKPaths.lexical(commonDirectory))) else { return }
        defer { folder.release() }
        _ = folder.removeTree(profileName(adminDirectoryName))
    }

    /// The app's matcher (3.12.2), identical (the parity test compares them on the documented keys).
    package static func matches(_ pattern: String, key: String, caseInsensitiveSubsection: Bool) -> Bool {
        guard let key = KeyParts(key), let pattern = PatternParts(pattern) else { return false }
        guard SDKBytes.lower(key.section) == SDKBytes.lower(pattern.section) else { return false }
        func subsectionEquals(_ literal: [UInt8], _ actual: [UInt8]) -> Bool {
            caseInsensitiveSubsection ? SDKBytes.lower(literal) == SDKBytes.lower(actual) : literal == actual
        }
        switch pattern.form {
        case .name(let name):
            return key.subsection == nil && SDKBytes.lower(key.name) == SDKBytes.lower(name)
        case .anyNameNoSubsection:
            return key.subsection == nil
        case .wholeSection:
            return true
        case .subsection(let literal, let name):
            guard let actual = key.subsection else { return false }
            if let literal, !subsectionEquals(literal, actual) { return false }
            guard let name else { return true }
            return SDKBytes.lower(key.name) == SDKBytes.lower(name)
        case .subtree(let literal):
            guard let actual = key.subsection else { return false }
            guard let literal else { return true }
            if subsectionEquals(literal, actual) { return true }
            guard actual.count > literal.count, actual[literal.count] == UInt8(ascii: ".") else { return false }
            return subsectionEquals(literal, Array(actual[0..<literal.count]))
        }
    }

    /// The same pure function as the app's `HostGitProfile` (3.12.4): the replay takes the call's verb and arguments, so a
    /// rename renames the subsection; a `nil` value is a valueless entry.
    ///
    /// Every list is `["config", "--file", configFile, …]`: renames first, then removals, then per changed carried key
    /// `--unset-all` and `--add`. `arguments` are the call's arguments after its verb (what the SDK runner passes). A
    /// change that would need a valueless entry appended (git has no form for it) gives the whole replay up: the result
    /// is then `replayGaveUp`, never `[]`, which means nothing to replay (review S3).
    package static func replayArguments(
        before: [(key: String, value: String?)], after: [(key: String, value: String?)],
        verb: String, arguments: [String], configFile: String
    ) -> [[String]] {
        let base = ["config", "--file", configFile]
        let options = Array(arguments.prefix { $0 != "--" })
        let positional = options.filter { !$0.hasPrefix("-") }
        var lists: [[String]] = []
        var old: [ConfigEntry] = before.map { (key: $0.key, value: $0.value) }
        let new: [ConfigEntry] = after.map { (key: $0.key, value: $0.value) }

        // A renamed subsection keeps the user's uncarried keys: `remote rename X Y` (and `branch -m|-M X Y`).
        var rename: (section: String, from: String, to: String)?
        if verb == "remote", positional.first == "rename", positional.count >= 3 {
            rename = ("remote", positional[1], positional[2])
        } else if verb == "branch", options.contains(where: { ["-m", "-M", "--move"].contains($0) }),
            positional.count >= 2
        {
            rename = ("branch", positional[positional.count - 2], positional[positional.count - 1])
        }
        if let rename {
            let oldSubs = subsections(of: old, section: rename.section)
            let newSubs = subsections(of: new, section: rename.section)
            let from = Array(rename.from.utf8)
            let to = Array(rename.to.utf8)
            if oldSubs.contains(from), !newSubs.contains(from), newSubs.contains(to), !oldSubs.contains(to) {
                lists.append(
                    base + ["--rename-section", "\(rename.section).\(rename.from)", "\(rename.section).\(rename.to)"])
                old = old.map { entry -> ConfigEntry in
                    guard let parts = KeyParts(entry.key), SDKBytes.lower(parts.section) == Array(rename.section.utf8),
                        parts.subsection == from
                    else { return entry }
                    let name = String(decoding: parts.name, as: UTF8.self)
                    return ("\(rename.section).\(rename.to).\(name)", entry.value)
                }
            }
        }

        // Whole subsections go only for `remote remove` and `branch -d|-D`.
        var removed: [(section: String, subsection: String)] = []
        if verb == "remote", let sub = positional.first, sub == "remove" || sub == "rm", positional.count >= 2 {
            removed.append(("remote", positional[1]))
        } else if verb == "branch", options.contains(where: { option in
            option == "--delete"
                || (option.hasPrefix("-") && !option.hasPrefix("--") && (option.contains("d") || option.contains("D")))
        }) {
            removed += positional.map { (section: "branch", subsection: $0) }
        }
        for gone in removed {
            let sub = Array(gone.subsection.utf8)
            guard subsections(of: old, section: gone.section).contains(sub),
                !subsections(of: new, section: gone.section).contains(sub)
            else { continue }
            lists.append(base + ["--remove-section", "\(gone.section).\(gone.subsection)"])
            old.removeAll { entry in
                guard let parts = KeyParts(entry.key) else { return false }
                return SDKBytes.lower(parts.section) == Array(gone.section.utf8) && parts.subsection == sub
            }
        }

        // Carried keys whose value lists differ (the repository's own rule: never a `userFilesOnly` key).
        var keys: [[UInt8]] = []
        var seen = Set<[UInt8]>()
        for entry in old + new {
            let bytes = Array(entry.key.utf8)
            if seen.insert(bytes).inserted { keys.append(bytes) }
        }
        for keyBytes in keys {
            let key = String(decoding: keyBytes, as: UTF8.self)
            guard carries(key, fromUserFiles: false) else { continue }
            let was = old.filter { Array($0.key.utf8) == keyBytes }.map { $0.value }
            let now = new.filter { Array($0.key.utf8) == keyBytes }.map { $0.value }
            if SDKBytes.sameValues(was, now) { continue }
            if now.contains(where: { $0 == nil }) {
                // git has no form that writes a valueless entry: only an append of valued entries can be replayed.
                guard was.count < now.count, SDKBytes.sameValues(was, Array(now[0..<was.count])) else {
                    return replayGaveUp
                }
                let appended = now[was.count...]
                guard !appended.contains(where: { $0 == nil }) else { return replayGaveUp }
                for value in appended { lists.append(base + ["--add", key, value ?? ""]) }
                continue
            }
            if !was.isEmpty { lists.append(base + ["--unset-all", key]) }
            for value in now { lists.append(base + ["--add", key, value ?? ""]) }
        }
        return lists
    }

    /// Pure: the bytes a `.git` file must hold when `content` names `<profileCommonDirectory>/worktrees/<n>`; else nil.
    package static func fixedPointer(_ content: [UInt8], profileCommonDirectory: String, commonDirectory: String)
        -> [UInt8]?
    {
        // Parsed as bytes (h3-sdk-fix-4-p2, review 10): ASCII white space trimmed, then `gitdir:` and spaces or tabs;
        // content that is not UTF-8 is no pointer to fix (decoding it would name another directory).
        guard let text = SDKPaths.trimmedText(content), let named = SDKPaths.afterPrefix(text, "gitdir:").map(SDKPaths.lexical)
        else { return nil }
        let prefix = Array((SDKPaths.lexical(profileCommonDirectory) + "/worktrees/").utf8)
        let namedBytes = Array(named.utf8)
        guard SDKPaths.isAbsolute(named), namedBytes.count > prefix.count, namedBytes.starts(with: prefix) else {
            return nil
        }
        let name = String(decoding: namedBytes[prefix.count...], as: UTF8.self)
        guard SDKPaths.isComponent(name) else { return nil }
        return Array("gitdir: \(SDKPaths.lexical(commonDirectory))/worktrees/\(name)\n".utf8)
    }

    /// The SDK's copy of `HostGitProfile.applyReplay`, by descriptor writes (3.12.4, 3.12.7). False when the replay gave
    /// up. `commonIdentity` is the `lstat` of `commonDirectory` the SDK runner took before the spawn; a descriptor of
    /// `commonDirectory` whose identity differs gives up before anything is installed (one line is logged).
    package static func applyReplay(
        arguments: [[String]], commonDirectory: String, commonIdentity: (device: UInt64, inode: UInt64),
        gitExecutable: String, scratchRoot: String
    ) async -> Bool {
        let common = SDKPaths.lexical(commonDirectory)
        let h8 = String(repositoryKey(common).prefix(8))
        func lost(_ reason: String) -> Bool {
            log("hostgit.profile.after runner=sdk repo=\(h8) replay=lost reason=\(reason)")
            return false
        }
        guard !arguments.isEmpty else { return true }
        // `replayArguments` gave up (a valueless entry git has no form to write): lost, nothing opened.
        if arguments == replayGaveUp { return lost("valueless") }
        for list in arguments where list.count < 4 || list[0] != "config" || list[1] != "--file" {
            return lost("argument-form")
        }
        guard let commonDir = SDKDir.at(common) else { return lost("open") }
        defer { commonDir.release() }
        guard let identity = commonDir.identity(),
            identity == EntryIdentity(device: commonIdentity.device, inode: commonIdentity.inode)
        else { return lost("common-identity") }

        // git's own lock, retried every 50 ms for up to two seconds.
        guard let lock = await takeLockRetrying(commonDir, "config") else { return lost("lock") }
        var consumed = false
        defer { if !consumed { commonDir.abandonLock(lock) } }

        let bytes: Data
        switch commonDir.readFile("config", limit: 1 << 20) {
        case .data(let data): bytes = data
        case .absent: bytes = Data()
        case .refused: return lost("config-not-regular")
        }
        guard let scratch = SDKDir.at(SDKPaths.lexical(scratchRoot)) else { return lost("scratch") }
        defer { scratch.release() }
        let folderName = "replay-\(UUID().uuidString)"
        guard scratch.makeDirectory(folderName) else { return lost("scratch") }
        defer { _ = scratch.removeTree(folderName) }
        guard let folder = scratch.child(folderName) else { return lost("scratch") }
        defer { folder.release() }
        guard folder.createFile("config", data: bytes, mode: 0o600) else { return lost("scratch") }
        let copy = folder.path + "/config"

        for list in arguments {
            var args = list
            args[2] = copy
            guard let result = await runGit(args, gitExecutable, environment: isolatedConfigEnvironment) else {
                return lost("git")
            }
            if result.status == 0 { continue }
            let action = args[3]
            // `--unset-all` of an absent key exits 5; a section the real config does not hold cannot be renamed or
            // removed, and the carried keys that follow still land.
            if action == "--unset-all" && result.status == 5 { continue }
            if action == "--rename-section" || action == "--remove-section" { continue }
            return lost("git")
        }
        guard case .data(let replayed) = folder.readFile("config", limit: 2 << 20) else { return lost("copy") }
        guard commonDir.fillLock(lock, data: replayed, modeOf: "config") else { return lost("install") }
        consumed = true
        guard commonDir.commitLock(lock) else { return lost("install") }
        return true
    }

    /// The SDK's copy of `HostGitProfile.fixUpWorktree`, by descriptor writes. False when there was nothing to fix.
    ///
    /// The SDK's link-free walk for the path itself: `path` must be a real directory (`lstat`), opened `O_NOFOLLOW` below
    /// its parent's `realpath` and compared by identity. The pointer is rewritten when it names `S`. Then, whenever the
    /// pointer named `<S>/worktrees/<n>` or already `<C>/worktrees/<n>` (git 2.56 writes the latter), the
    /// `config.worktree` copy of 3.12.4, as the app makes it (review S4): only when `<C>/config` sets
    /// `extensions.worktreeConfig`, from the calling git directory's existing file, into the admin directory whose
    /// `gitdir` names `<path>/.git`, filtered as git's `copy_filtered_worktree_config` filters it (the `core.bare` entries
    /// matching `true` when `core.bare` is true, and every `core.worktree`). Data only: a failed copy changes nothing else.
    package static func fixUpWorktree(commonDirectory: String, profileDirectory: String, path: String) -> Bool {
        let common = SDKPaths.lexical(commonDirectory)
        let target = SDKPaths.lexical(path)
        guard SDKPaths.isAbsolute(target), let worktree = SDKPaths.openRealDirectory(target) else { return false }
        defer { worktree.release() }
        guard case .data(let content) = worktree.readFile(".git", limit: 4096) else { return false }
        let profile = SDKPaths.lexical(profileDirectory)
        let bytes = [UInt8](content)
        let profileForms = [profile] + (SDKPaths.canonical(profile).map { [SDKPaths.lexical($0)] } ?? [])
        var rewritten = false
        if let fixed = profileForms.lazy.compactMap({
            fixedPointer(bytes, profileCommonDirectory: $0, commonDirectory: common)
        }).first {
            guard worktree.replaceFile(".git", data: Data(fixed), mode: 0o644) else { return false }
            rewritten = true
        }
        if let name = (profileForms + [common]).lazy.compactMap({ adminName(bytes, under: $0) }).first {
            copyWorktreeConfig(common: common, profile: profile, name: name, worktreePath: target)
        }
        return rewritten
    }

    /// The app's refused verbs and flags, and every `commit` form but `--allow-empty` ones; nil when none.
    /// h3-sdk-fix-3: the app's table (`RefusedForms`, rounds d-fix-3 item 7 and 6a SF4): `branch -m|-M|--move` (and a
    /// prefix of `--move` git takes), `worktree prune|repair`, `worktree remove` without `--force` (or a prefix), a
    /// shallow-writing flag (or a prefix of at least four characters), `rm` without `-f`/`--force` (its
    /// local-modification check starts `git status` inside a populated submodule), `rebase`, `cherry-pick`, `revert` and
    /// `am` with any prefix of `--continue`, `--skip` or `--edit-todo` (`--edit` exempt for cherry-pick and revert),
    /// `merge` and `rebase` with a strategy, `submodule`, `sparse-checkout`, `bisect run`; and every `commit` form but
    /// `--allow-empty` ones (the package's own, stricter rule: it commits only with `commit-tree`). The results are fixed
    /// texts, never a byte of `args`. No package caller issues any of these.
    package static func refusedArgument(in args: [String]) -> String? {
        guard let index = verbIndex(args) else { return nil }
        let verb = args[index]
        let rest = Array(args[(index + 1)...])
        switch verb {
        case "branch":
            if let refused = SDKRefusedForms.branch(rest) { return refused }
        case "worktree":
            if let refused = SDKRefusedForms.worktree(rest) { return refused }
        case "commit":
            return rest.prefix { $0 != "--" }.contains("--allow-empty") ? nil : "commit"
        case "rm":
            if let refused = SDKRefusedForms.rm(rest) { return refused }
        case "rebase", "cherry-pick", "revert", "am":
            if let refused = SDKRefusedForms.sequencerAction(verb, rest) { return refused }
            if verb == "rebase", let refused = SDKRefusedForms.strategy("rebase", rest) { return refused }
        case "merge":
            if let refused = SDKRefusedForms.strategy("merge", rest) { return refused }
        case "submodule":
            return SDKRefusedForms.submodule
        case "sparse-checkout":
            return SDKRefusedForms.sparseCheckout
        case "bisect":
            if SDKRefusedForms.positionals(rest).first == "run" { return SDKRefusedForms.bisectRun }
        default:
            break
        }
        return SDKRefusedForms.shallowFlag(rest, flags: shallowWritingFlags)
    }
}

// MARK: - Internal to HydrangeaCore (the SDK runner and the tests; not part of the frozen contract)

extension HostGitSDKProfile {
    #if DEBUG
    /// Tests only (review M1): the global config file the builder's listing of the user's own entries reads, with no
    /// system file, so a test never reads the real user's files. Task-local, never process-wide.
    @TaskLocal static var testUserGlobalConfig: String?
    /// Tests only (h3-sdk-fix-4-p2): the base of git's default user files (`$XDG_CONFIG_HOME`, else `$HOME/.config`) the
    /// builder names in `S/global`, so a test never reads the real user's `git/ignore`. Task-local, never process-wide.
    @TaskLocal static var testConfigHome: String?
    #endif

    /// What `replayArguments` returns when it gives up (review S3): one list that is no real argument list (every real
    /// one starts `config --file`), so the runner tells it from "nothing to replay" (`[]`); `applyReplay` answers it
    /// with false and LOG18 `replay=lost reason=valueless`, which fails the call (status 128, 4.3).
    static let replayGaveUp: [[String]] = [["--hydrangea-replay-gave-up"]]

    /// Holds the per-`C` gate of the builder (3.12.2's per-`C` actor, review S9) for a config-writing call, from its
    /// before-listing to its installed replay: builds and refreshes of any `S` of that `C` wait for `release()`. Take it
    /// only after `builtProfile` returned (the build would otherwise wait on itself) and with no spawn slot held. Every
    /// git call made while it is held (the listings, the replay's `config --file`) has no location, so none waits on it.
    static func holdRepository(commonDirectory: String) async -> HostGitSDKRepositoryHold {
        await SDKBuildGate.shared.hold(repositoryKey(SDKPaths.lexical(commonDirectory)))
    }
}

/// One hold of the builder's per-`C` gate; `release()` may be called any number of times, the first one counts.
final class HostGitSDKRepositoryHold: @unchecked Sendable {
    private let lock = NSLock()
    private var isReleased = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func release() {
        let resumed = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard !isReleased else { return [] }
            isReleased = true
            defer { waiters = [] }
            return waiters
        }
        for waiter in resumed { waiter.resume() }
    }

    fileprivate func released() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let done = lock.withLock { () -> Bool in
                if isReleased { return true }
                waiters.append(continuation)
                return false
            }
            if done { continuation.resume() }
        }
    }
}

/// Section 3.12.4: the SDK's copy of `HostGitWorktreeAdmin`, replacing its `worktree prune` calls and the lanes' removal of
/// an admin directory read from a `.git` file.
package enum HostGitSDKWorktreeAdmin {
    /// The SDK's copy of `HostGitWorktreeAdmin.prune`; also removes the admin directory's `S` under `profileRoot` when one
    /// is given.
    ///
    /// Only when `path` no longer exists; only entries of `<C>/worktrees` (opened `O_DIRECTORY | O_NOFOLLOW` below a
    /// common directory that passes the structural rule and step 5a) whose `gitdir` names `<path>/.git`; never a locked
    /// entry (git's prune skips those too); removed by `unlinkat` relative to descriptors, a link removed as an entry.
    package static func prune(commonDirectory: String, path: String, profileRoot: String?) throws -> Bool {
        let common = SDKPaths.lexical(commonDirectory)
        let target = SDKPaths.lexical(path)
        guard SDKPaths.isAbsolute(target), SDKPaths.kind(atPath: target) == .missing else { return false }
        let commonDir = try SDKPaths.openCheckedCommon(common).get()
        defer { commonDir.release() }
        guard let worktrees = commonDir.child("worktrees") else {
            if commonDir.kind(of: "worktrees") == .missing { return false }
            throw HostGitSDKRefusal.linkBelowRoot
        }
        defer { worktrees.release() }
        let wanted = [target + "/.git", SDKPaths.canonicalForComparison(target + "/.git")]
        var removed = false
        for name in (worktrees.names() ?? []).sorted() where worktrees.kind(of: name) == .directory {
            guard let admin = worktrees.child(name) else { continue }
            var stale = false
            if admin.kind(of: "locked") == .missing, let named = SDKPaths.namedPath(in: admin, file: "gitdir") {
                stale = wanted.contains(named) || wanted.contains(SDKPaths.canonicalForComparison(named))
            }
            admin.release()
            guard stale, worktrees.removeTree(name) else { continue }
            removed = true
            if let profileRoot {
                HostGitSDKProfile.removeProfile(commonDirectory: common, adminDirectoryName: name, root: profileRoot)
            }
        }
        return removed
    }

    /// The SDK's copy of `HostGitWorktreeAdmin.removeAdminDirectory`; also removes the admin directory's `S` under
    /// `profileRoot` when one is given.
    ///
    /// `name` must be one component; the entry opened under it is matched by identity in the listing, and the listed
    /// name is what is removed (and whose `S` goes). Nothing to do when the entry is absent.
    package static func removeAdminDirectory(commonDirectory: String, named name: String, profileRoot: String?) throws {
        guard SDKPaths.isComponent(name) else { throw HostGitSDKRefusal.pointerMismatch }
        let common = SDKPaths.lexical(commonDirectory)
        let commonDir = try SDKPaths.openCheckedCommon(common).get()
        defer { commonDir.release() }
        guard let worktrees = commonDir.child("worktrees") else {
            if commonDir.kind(of: "worktrees") == .missing { return }
            throw HostGitSDKRefusal.linkBelowRoot
        }
        defer { worktrees.release() }
        guard let opened = worktrees.child(name) else {
            if worktrees.kind(of: name) == .missing { return }
            throw HostGitSDKRefusal.pointerMismatch
        }
        let identity = opened.identity()
        opened.release()
        guard let identity,
            let listed = worktrees.names()?.sorted().first(where: {
                worktrees.kind(of: $0) == .directory && worktrees.identity(of: $0) == identity
            })
        else { throw HostGitSDKRefusal.pointerMismatch }
        guard worktrees.removeTree(listed) else { throw HostGitSDKRefusal.pointerMismatch }
        if let profileRoot {
            HostGitSDKProfile.removeProfile(commonDirectory: common, adminDirectoryName: listed, root: profileRoot)
        }
    }

    /// `LaneWorktree.pointAdmin`'s write of `<C>/worktrees/<name>/gitdir`, by descriptors, only into a direct child of the
    /// `worktrees` folder of a common directory that passes the structural rule and step 5a; false when refused.
    ///
    /// Writes `dotGit` and a newline (as `pointAdmin` did) to a temporary entry and `renameat`s it onto `gitdir`.
    package static func writeGitdir(commonDirectory: String, named name: String, pointingAt dotGit: String) -> Bool {
        guard SDKPaths.isComponent(name),
            case .success(let commonDir) = SDKPaths.openCheckedCommon(SDKPaths.lexical(commonDirectory))
        else { return false }
        defer { commonDir.release() }
        guard let worktrees = commonDir.child("worktrees") else { return false }
        defer { worktrees.release() }
        guard let admin = worktrees.child(name) else { return false }
        defer { admin.release() }
        return admin.replaceFile("gitdir", data: Data((dotGit + "\n").utf8), mode: 0o644)
    }

    /// Creates `locked` holding `contents` (`O_CREAT | O_EXCL | O_NOFOLLOW`) in `<C>/worktrees/<name>`, only when `name` is
    /// one component, `commonDirectory` passes the structural rule and step 5a, and the entry is a registry entry of it;
    /// false when refused or when `locked` exists.
    package static func createLockedFile(commonDirectory: String, named name: String, contents: Data) -> Bool {
        withRegistryEntry(commonDirectory, name) { admin in
            admin.createFile("locked", data: contents, mode: 0o644)
        } ?? false
    }

    /// Removes `locked` only when it is a regular file (`fstatat` without following, then `unlinkat` without
    /// `AT_REMOVEDIR`, relative to the entry's descriptor), never a directory or a link called `locked`; true when it was
    /// removed or absent.
    package static func removeLockedFile(commonDirectory: String, named name: String) -> Bool {
        withRegistryEntry(commonDirectory, name) { admin in
            switch admin.kind(of: "locked") {
            case .missing: return true
            case .regular: return admin.removeEntry("locked")
            default: return false
            }
        } ?? false
    }

    /// Runs `body` with a descriptor of `<C>/worktrees/<name>` when `name` is one component, `C` passes the structural
    /// rule and step 5a, and the entry's `commondir` names `C` (`LaneWorktree.isRegistryEntry`'s check). Nil otherwise.
    private static func withRegistryEntry<T>(_ commonDirectory: String, _ name: String, _ body: (SDKDir) -> T) -> T? {
        let common = SDKPaths.lexical(commonDirectory)
        guard SDKPaths.isComponent(name), case .success(let commonDir) = SDKPaths.openCheckedCommon(common) else {
            return nil
        }
        defer { commonDir.release() }
        guard let worktrees = commonDir.child("worktrees") else { return nil }
        defer { worktrees.release() }
        guard let admin = worktrees.child(name) else { return nil }
        defer { admin.release() }
        guard let named = SDKPaths.namedPath(in: admin, file: "commondir"),
            SDKPaths.same(named, common) || SDKPaths.canonical(named).map({ SDKPaths.same($0, common) }) == true
        else { return nil }
        return body(admin)
    }
}

// MARK: - Added after the freeze (h3-sdk-fix-2, the SDK delta review's MF1 and MF5)

extension HostGitSDKProfile {
    /// Added after the freeze (review MF1): where a scratch index of the package lives. Never under a repository: an
    /// agent writes the git directory, and a crafted entry (`../x`) in an index there makes the automatic `add -A` hash a
    /// file outside the work tree into the objects (and a link at its name turns git's lockfile into an overwrite).
    ///
    /// `<profile root>/index/<16 hex of the git directory>-<purpose>`: the same root as the profile's (`root`, from the
    /// augmenter's output only, review M2), the `index` folder created through a descriptor of the root, mode 0700, owned
    /// by the process's user; a link at the root or at `index` refuses (nil). `purpose` is one of a closed set:
    /// `snapshot` and `root-probe` are persistent (one file per git directory, kept for their stat cache);
    /// `validation`, `convergence` and `staged` (the capture's copy of a real index, written once and handed to
    /// `write-tree`) get a fresh UUID suffix on every call (the caller removes the file). Nil for any
    /// other purpose, when no root is usable, or when the folder lies inside the repository of `gitDirectory`.
    package static func scratchIndexPath(gitDirectory: String, purpose: String) -> String? {
        guard ScratchIndexes.persistent.contains(purpose) || ScratchIndexes.unique.contains(purpose),
            SDKPaths.isAbsolute(gitDirectory)
        else { return nil }
        var augmented: [String: String]?
        if let augment = GitRunner.searchEnvironmentAugmenter {
            augmented = GitRunner.augmentedSearchEnvironment(ProcessInfo.processInfo.environment, augment)
        }
        guard let root = root(augmentedSearchEnvironment: augmented),
            let folder = ScratchIndexes.folder(root: root)
        else { return nil }
        defer { folder.release() }
        let own = SDKPaths.canonical(gitDirectory).map { SDKPaths.lexical($0) } ?? SDKPaths.lexical(gitDirectory)
        for repositoryRoot in ScratchIndexes.repositoryRoots(of: own) + ScratchIndexes.repositoryRoots(of: gitDirectory)
        where SDKPaths.isInside(folder.path, repositoryRoot) {
            return nil
        }
        var name = repositoryKey(own) + "-" + purpose
        if ScratchIndexes.unique.contains(purpose) { name += "-" + UUID().uuidString }
        // Only this process's user writes the folder; anything but a regular file at the name is set aside.
        for entry in [name, name + ".lock"] {
            switch folder.kind(of: entry) {
            case .missing, .regular: continue
            default: guard folder.removeTree(entry) else { return nil }
            }
        }
        return folder.path + "/" + name
    }

    /// The scratch indexes' closed set of purposes and their folder.
    private enum ScratchIndexes {
        static let persistent: Set<String> = ["snapshot", "root-probe"]
        static let unique: Set<String> = ["validation", "convergence", "staged"]

        /// `<root>/index`, opened without following a link, 0700 and the process user's.
        static func folder(root: String) -> SDKDir? {
            guard let rootDir = SDKDir.at(root) else { return nil }
            defer { rootDir.release() }
            guard let folder = rootDir.childCreating("index") else { return nil }
            #if !os(Windows)
            var status = stat()
            guard fstat(folder.descriptor, &status) == 0, status.st_uid == geteuid(),
                (status.st_mode & 0o077) == 0 || fchmod(folder.descriptor, 0o700) == 0
            else {
                folder.release()
                return nil
            }
            #endif
            return folder
        }

        /// The folders of the repository a git directory belongs to: the git directory, a main work tree (`<W>/.git`'s
        /// `W`), and for `<C>/worktrees/<n>` the common directory and its work tree.
        static func repositoryRoots(of gitDirectory: String) -> [String] {
            // Cut and compared as bytes (review 10: corelibs `NSString` path API cuts at clusters on Linux).
            let git = SDKPaths.lexical(gitDirectory)
            var roots = [git]
            let parent = SDKPaths.parent(git)
            if SDKPaths.lastName(git) == Array(".git".utf8) { roots.append(parent) }
            if SDKPaths.lastName(parent) == Array("worktrees".utf8) {
                let common = SDKPaths.parent(parent)
                roots.append(common)
                if SDKPaths.lastName(common) == Array(".git".utf8) { roots.append(SDKPaths.parent(common)) }
            }
            return roots
        }
    }
}

extension HostGitSDKWorktreeAdmin {
    /// Added after the freeze (review MF5): the administrative entry of a lane, or nil. The lane's `.git` is
    /// agent-written, so the entry it names is accepted only when every one of these holds:
    /// - `<lane>/.git` is a regular file (read without following a link) holding `gitdir: <C>/worktrees/<n>`, absolute,
    ///   `<n>` one component; `C`'s parent resolved with `realpath(3)` (review S11);
    /// - `C` passes the structural rule and step 5a (`openCheckedCommon`), and `<C>/worktrees/<n>` is a real directory;
    /// - the entry's `commondir` names `C`, and its `gitdir` names `<lane>/.git` (lexically, or both resolved), so it is
    ///   this lane's own entry and no other worktree's;
    /// - when `repository` is given, `C` is that repository's own common directory (the repository the package recorded
    ///   for the lane, never the one the pointer names). A caller that has a recorded repository must pass it.
    /// Callers remove, lock or unlock through the frozen functions with the result. Stated limit: the entry can change
    /// between this check and the caller's removal (the removal still matches the opened entry by identity).
    package static func laneEntry(lane: String, repository: String?) -> (commonDirectory: String, name: String)? {
        let lanePath = SDKPaths.lexical(lane)
        guard SDKPaths.isAbsolute(lanePath),
            case .data(let bytes) = SDKPaths.readNamedFile(lanePath + "/.git", limit: 4096)
        else { return nil }
        // h3-sdk-fix-4-p2 (review 10 S2-1): the line, the prefix and the path are cut as BYTES. corelibs Foundation's
        // `NSString.lastPathComponent` cuts at clusters on Linux, so `gitdir: <C>/worktrees/x/\u{301}y` gave the name
        // `x/\u{301}y`, which passed the component test and was opened through a link `x` before `gitdir` and `locked`
        // were written there. A line that is not UTF-8 names no entry.
        let firstLine = Array([UInt8](bytes).prefix { $0 != 0x0A })
        guard let line = SDKPaths.trimmedText(firstLine), let named = SDKPaths.afterPrefix(line, "gitdir:"),
            SDKPaths.isAbsolute(named)
        else { return nil }
        let admin = SDKPaths.lexical(named)
        let registry = SDKPaths.parent(admin)
        let name = String(decoding: SDKPaths.lastName(admin), as: UTF8.self)
        guard SDKPaths.isComponent(name), SDKPaths.lastName(registry) == Array("worktrees".utf8) else { return nil }
        let lexicalCommon = SDKPaths.parent(registry)
        guard let parent = SDKPaths.canonical(SDKPaths.parent(lexicalCommon)) else { return nil }
        let common = SDKPaths.lexical(parent + "/" + String(decoding: SDKPaths.lastName(lexicalCommon), as: UTF8.self))
        guard case .success(let commonDir) = SDKPaths.openCheckedCommon(common) else { return nil }
        defer { commonDir.release() }
        guard let worktrees = commonDir.child("worktrees") else { return nil }
        defer { worktrees.release() }
        guard let entry = worktrees.child(name) else { return nil }
        defer { entry.release() }
        guard let commondir = SDKPaths.namedPath(in: entry, file: "commondir"),
            SDKPaths.same(commondir, common) || SDKPaths.canonical(commondir).map({ SDKPaths.same($0, common) }) == true,
            let gitdir = SDKPaths.namedPath(in: entry, file: "gitdir")
        else { return nil }
        let dotGit = lanePath + "/.git"
        guard SDKPaths.same(gitdir, dotGit)
            || SDKPaths.same(SDKPaths.canonicalForComparison(gitdir), SDKPaths.canonicalForComparison(dotGit))
        else { return nil }
        if let repository {
            guard case .success(let found?) = HostGitHardening.location(cwd: repository, args: ["status"]),
                SDKPaths.same(found.commonDirectory, common)
            else { return nil }
        }
        return (common, name)
    }
}

// MARK: - The builder

private typealias ConfigEntry = (key: String, value: String?)

private struct BuildRequest: Sendable {
    let common: String
    let gitDirectory: String
    let isBare: Bool
    let root: String
    let git: String
    let carriesFilters: Bool
    /// The work tree the runner's location check found (review SF1), or nil.
    var workTree: String? = nil
}

private struct BuildOutcome: Sendable {
    let directory: String?
    let requiredFilters: [String]
    let refusal: HostGitSDKRefusal?
    var stagingUnavailable = false
}

/// What one build or refresh writes into `S`.
private struct ProfileContents {
    var config: [ConfigEntry]
    var configText: String
    var worktreeKeys: [ConfigEntry]?
    var worktreeKeysText: String?
    var global: [ConfigEntry]
    var globalText: String
    var exclude: Data?
    var copies: [(name: String, data: Data)]
    var requiredFilters: [String]
    var dropped: Int
    /// A repository excludes or attributes file that could not be copied (3.12.2): the staging verbs are unavailable.
    var stagingUnavailable: Bool
    /// The canonical paths of the repository's named files, and their stamps taken before they were read.
    var namedPaths: [String]
    var namedStamp: String
}

/// What the stamp file of an `S` records: its stamp line, the staging flag, the named files and the required filters.
private struct RecordedStamp {
    let stamp: String
    let stagingUnavailable: Bool
    let namedPaths: [String]
    let filters: [String]
}

/// One builder per common directory in this process (3.12.2's per-`C` actor); other processes meet at the rename.
private actor SDKBuildGate {
    static let shared = SDKBuildGate()
    private var tails: [String: Task<Void, Never>] = [:]

    func run(_ key: String, _ body: @escaping @Sendable () async -> BuildOutcome) async -> BuildOutcome {
        let previous = tails[key]
        let work = Task<BuildOutcome, Never> {
            _ = await previous?.value
            return await body()
        }
        tails[key] = Task { _ = await work.value }
        return await work.value
    }

    /// Waits for every earlier build, refresh and hold of `key`; later ones wait until the hold is released.
    func hold(_ key: String) async -> HostGitSDKRepositoryHold {
        let previous = tails[key]
        let hold = HostGitSDKRepositoryHold()
        tails[key] = Task {
            _ = await previous?.value
            await hold.released()
        }
        _ = await previous?.value
        return hold
    }
}
extension HostGitSDKProfile {
    private static let worktreeKeysFileName = "config.worktree-carried"
    private static let stampFileName = "hydrangea-stamp"
    /// The entries of `S` that are links to the same names in `C` (3.12.2's table).
    private static let linkedChildren = [
        "objects", "shallow", "refs", "packed-refs", "reftable", "worktrees", "rr-cache", "lfs", "HEAD",
    ]
    /// Flags refused in the profile because git would replace the `shallow` link (3.12.2), as the app's.
    private static let shallowWritingFlags = [
        "--depth", "--deepen", "--shallow-since", "--shallow-exclude", "--unshallow", "--update-shallow",
    ]
    private static let lockTimeoutKeys: Set<String> = ["core.filesreflocktimeout", "core.packedrefstimeout"]
    private static let lockTimeoutCapMilliseconds = 5000
    /// The git calls made here take no spawn slot (a timeout above the gate's ceiling): the call that asked for the
    /// profile may hold one already.
    private static let nestedTimeout: TimeInterval = 300

    #if os(Windows)
    private static let neutralDirectory = NSTemporaryDirectory()
    private static let isolatedConfigEnvironment = ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "NUL"]
    #else
    /// `git config --file` runs here: no repository above it to locate (a home folder that is a repository is not met).
    private static let neutralDirectory = "/"
    private static let isolatedConfigEnvironment = ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]
    #endif

    fileprivate static func log(_ line: String) {
        hostGitProfileLog.notice("\(line, privacy: .public)")
    }

    /// The first 16 hex digits of SHA-256 of `text`'s UTF-8 bytes.
    fileprivate static func repositoryKey(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        let hex = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        for byte in digest.prefix(8) {
            out.append(hex[Int(byte >> 4)])
            out.append(hex[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    fileprivate static func profileName(_ adminDirectoryName: String?) -> String {
        adminDirectoryName.map { "wt-" + repositoryKey($0) } ?? "main"
    }

    // MARK: Keys

    /// The hard guard: a key that names a program, a hook, a file git would execute, or an include never reaches a built
    /// config, whatever `carried` says. `core.fsmonitor` among them: `commit` runs it even against a `-c` pin.
    private static let programSections: Set<String> = [
        "hook", "filter", "alias", "gpg", "include", "includeif", "trailer", "uploadpack", "receive", "bundle", "pager",
        "browser", "man", "difftool", "mergetool", "guitool", "sendemail", "instaweb", "imap",
    ]
    private static let programKeys: Set<String> = [
        "core.fsmonitor", "core.hookspath", "core.editor", "core.pager", "core.askpass", "core.sshcommand",
        "core.gitproxy", "core.alternaterefscommand", "core.worktree", "core.excludesfile", "core.attributesfile",
        "core.fsmonitorhookversion", "sequence.editor", "diff.external", "diff.tool", "diff.guitool", "merge.tool",
        "merge.guitool", "credential.helper", "web.browser", "ssh.variant", "extensions.worktreeconfig",
        "gc.recentobjectshook", "interactive.difffilter", "commit.template", "init.templatedir", "protocol.allow",
        "push.gpgsign",
    ]
    private static let programNamesInSubsection: Set<String> = [
        "driver", "textconv", "command", "helper", "cmd", "uploadpack", "receivepack", "vcs", "update", "mergeoptions",
    ]

    fileprivate static func namesAProgram(_ key: String) -> Bool {
        guard let parts = KeyParts(key) else { return true }
        let section = String(decoding: SDKBytes.lower(parts.section), as: UTF8.self)
        let name = String(decoding: SDKBytes.lower(parts.name), as: UTF8.self)
        if programSections.contains(section) { return true }
        // The app's guard additions (r1r6 item 5, review SF3): only the seven carried extensions, never with a
        // subsection; `fetch.fsck.skipList` (a file git dies on); the file, autostash and index-reading keys below.
        if section == "extensions" { return parts.subsection != nil || !carriedExtensions.contains(name) }
        if section == "fetch", let subsection = parts.subsection, SDKBytes.lower(subsection) == Array("fsck".utf8),
            name == "skiplist"
        {
            return true
        }
        if parts.subsection == nil {
            return programKeys.contains(section + "." + name) || guardedDataKeys.contains(section + "." + name)
        }
        return programNamesInSubsection.contains(name)
    }

    /// The seven `extensions.*` names 3.12.2 carries, as the app's `ProfileKeyGuard.carriedExtensions`.
    private static let carriedExtensions: Set<String> = [
        "objectformat", "compatobjectformat", "refstorage", "partialclone", "preciousobjects", "relativeworktrees", "noop",
    ]
    /// Keys that name no program but must never reach a profile file whatever the lists say (the app's guard): files git
    /// reads (N2), the three autostash switches (a `stash` child runs `status` inside a populated submodule) and the
    /// three index-reading keys (review 4, SF1).
    private static let guardedDataKeys: Set<String> = [
        "mailmap.file", "blame.ignorerevsfile", "diff.orderfile", "fsck.skiplist", "fetch.bundleuri",
        "rebase.autostash", "merge.autostash", "pull.autostash",
        "index.threads", "index.recordoffsettable", "index.recordendofindexentries",
    ]

    /// The hard guard by value (h3-sdk-fix-3, the app's r1r6 fix 2 `ProfileKeyGuard.refusedValue`): true for
    /// `extensions.refStorage` other than exactly `files` (since h3-sdk-fix-4-p2; compared as bytes: git's `strcmp`; git 2.56 takes
    /// `<format>://<path>` as where to keep every ref and reflog), for a valueless or `-`-leading
    /// `extensions.partialClone` (git passes it to the lazy `fetch` as an argument: `--upload-pack=<program>` ran a
    /// program, V on 2.47.3), and for `remote.<name>.promisor` or `remote.<name>.partialCloneFilter` whose `<name>`
    /// starts with `-` (both put the name on git's promisor list).
    private static func refusedValue(key: String, value: String?) -> Bool {
        guard let parts = KeyParts(key) else { return false }
        let section = SDKBytes.lower(parts.section)
        let name = SDKBytes.lower(parts.name)
        if section == Array("extensions".utf8), parts.subsection == nil {
            if name == Array("refstorage".utf8) {
                // h3-sdk-fix-4-p2 (review 6 R6-1): `reftable` is no longer carried (its `tables.list` lines are paths
                // git deletes through); `compose` refuses it with `.reftable` before this guard is reached.
                guard let value else { return true }
                return Array(value.utf8) != Array("files".utf8)
            }
            if name == Array("partialclone".utf8) {
                guard let value else { return true }
                return value.utf8.first == UInt8(ascii: "-")
            }
            return false
        }
        if section == Array("remote".utf8), let remote = parts.subsection,
            name == Array("promisor".utf8) || name == Array("partialclonefilter".utf8)
        {
            return remote.first == UInt8(ascii: "-")
        }
        return false
    }

    /// Carried from the user's files (`fromUserFiles`) or the repository: a `carried` pattern matches, no `neverCarried`
    /// one does, the hard guard agrees, and from the repository never a `userFilesOnly` key.
    ///
    /// h3-sdk-fix-6-r2 (found with h3-sdk-linux-1 V1): no `remote.<name>.*` entry whose `<name>` starts with `-`. git
    /// hands a remote's name to a child `git fetch` as its first argument with no `--` (`fetch --all`, `remote update`):
    /// a remote named `--upload-pack=<program>` in the repository's config made plain `git fetch --all` run the program
    /// (E, 2.47.3). Dropped (the profile keeps working without that remote), except `promisor` and
    /// `partialCloneFilter`, which go on to the hard guard by value and make the profile unavailable, as before.
    fileprivate static func carries(_ key: String, fromUserFiles: Bool) -> Bool {
        if let parts = KeyParts(key), SDKBytes.lower(parts.section) == Array("remote".utf8),
            parts.subsection?.first == UInt8(ascii: "-"),
            ![Array("promisor".utf8), Array("partialclonefilter".utf8)].contains(SDKBytes.lower(parts.name))
        {
            return false
        }
        guard !namesAProgram(key),
            carried.contains(where: { matches($0, key: key, caseInsensitiveSubsection: false) }),
            !neverCarried.contains(where: { matches($0, key: key, caseInsensitiveSubsection: true) })
        else { return false }
        if !fromUserFiles, userFilesOnly.contains(where: { matches($0, key: key, caseInsensitiveSubsection: true) }) {
            return false
        }
        return true
    }

    private static func section(of key: String) -> String {
        KeyParts(key).map { String(decoding: SDKBytes.lower($0.section), as: UTF8.self) } ?? ""
    }

    private static func capped(_ entry: ConfigEntry) -> ConfigEntry {
        guard lockTimeoutKeys.contains(entry.key) else { return entry }
        if let value = entry.value, let number = Int(value.trimmingCharacters(in: .whitespaces)), number >= 0,
            number <= lockTimeoutCapMilliseconds
        {
            return entry
        }
        return (entry.key, String(lockTimeoutCapMilliseconds))
    }

    private static func isTrue(_ value: String?) -> Bool {
        guard let value else { return true }
        let lowered = value.trimmingCharacters(in: .whitespaces).lowercased()
        if ["true", "yes", "on"].contains(lowered) { return true }
        return Int(lowered).map { $0 != 0 } ?? false
    }

    private static func subsections(of entries: [ConfigEntry], section: String) -> [[UInt8]] {
        entries.compactMap { entry in
            guard let parts = KeyParts(entry.key), SDKBytes.lower(parts.section) == Array(section.utf8) else {
                return nil
            }
            return parts.subsection
        }
    }

    /// The index of the verb in `args`, global options skipped (as `GitCredentialPolicy.subcommand(of:)` does).
    private static func verbIndex(_ args: [String]) -> Int? {
        let takesValue: Set<String> = [
            "-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--super-prefix", "--config-env",
        ]
        var index = 0
        while index < args.count {
            if !args[index].hasPrefix("-") { return index }
            index += takesValue.contains(args[index]) ? 2 : 1
        }
        return nil
    }

    // MARK: Config text

    /// `S/config`'s syntax: one header per run of entries of one section and subsection, every value double-quoted with
    /// git's escapes, a valueless entry as a bare name. Nil for an entry git's syntax cannot hold safely.
    fileprivate static func configText(_ entries: [ConfigEntry]) -> String? {
        var text = ""
        var currentSection: [UInt8]?
        var currentSubsection: [UInt8]?
        for entry in entries {
            guard let parts = KeyParts(entry.key), parts.isWritable else { return nil }
            if let value = entry.value, value.utf8.contains(0) { return nil }
            // The hard guard by value (the app's `ProfileKeyGuard.refusedValue`), for every profile file.
            if refusedValue(key: entry.key, value: entry.value) { return nil }
            if currentSection != parts.section || currentSubsection != parts.subsection {
                text += "[" + String(decoding: parts.section, as: UTF8.self)
                if let subsection = parts.subsection {
                    text += " \"" + escaped(String(decoding: subsection, as: UTF8.self), valueEscapes: false) + "\""
                }
                text += "]\n"
                currentSection = parts.section
                currentSubsection = parts.subsection
            }
            text += "\t" + String(decoding: parts.name, as: UTF8.self)
            if let value = entry.value { text += " = \"" + escaped(value, valueEscapes: true) + "\"" }
            text += "\n"
        }
        return text
    }

    private static func escaped(_ text: String, valueEscapes: Bool) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": out.append(contentsOf: "\\\\".unicodeScalars)
            case "\"": out.append(contentsOf: "\\\"".unicodeScalars)
            case "\n" where valueEscapes: out.append(contentsOf: "\\n".unicodeScalars)
            case "\t" where valueEscapes: out.append(contentsOf: "\\t".unicodeScalars)
            case "\u{8}" where valueEscapes: out.append(contentsOf: "\\b".unicodeScalars)
            default: out.append(scalar)
            }
        }
        return String(out)
    }

    /// `git config --null --list`: an entry is split at its first newline only when it has one; one with none is
    /// valueless.
    ///
    /// h3-sdk-fix-4-p2 (review 10): bytes that are not UTF-8 (possible on Linux) are never decoded to U+FFFD, which would
    /// carry another value (or name another file) than the one git reads. An entry whose key is not UTF-8 is left out;
    /// one whose value is not is left out too, except `core.excludesfile` and `core.attributesfile`, which become
    /// valueless so that the builder makes staging unavailable rather than fall back to another file, and the
    /// repository format keys (below).
    fileprivate static func parseListing(_ bytes: [UInt8]) -> [ConfigEntry] {
        bytes.split(separator: 0, omittingEmptySubsequences: true).compactMap { token -> ConfigEntry? in
            let newline = token.firstIndex(of: 0x0A)
            guard let key = HydrangeaPathBytes.string(Array(token[token.startIndex..<(newline ?? token.endIndex)])) else {
                return nil
            }
            guard let newline else { return (key, nil) }
            if let value = HydrangeaPathBytes.string(Array(token[(newline + 1)...])) { return (key, value) }
            if key == "core.excludesfile" || key == "core.attributesfile" { return (key, nil) }
            // The repository format keys are kept, repaired: git refuses a format it does not know, so the profile then
            // fails closed instead of reading the repository in another format than its own.
            if key == "core.repositoryformatversion" || key.utf8.starts(with: "extensions.".utf8) {
                return (key, String(decoding: token[(newline + 1)...], as: UTF8.self))
            }
            return nil
        }
    }

    fileprivate static func sameEntries(_ left: [ConfigEntry], _ right: [ConfigEntry]) -> Bool {
        guard left.count == right.count else { return false }
        for (a, b) in zip(left, right) {
            guard Array(a.key.utf8) == Array(b.key.utf8), SDKBytes.sameValues([a.value], [b.value]) else { return false }
        }
        return true
    }

    // MARK: git

    private static func runGit(_ args: [String], _ git: String, environment: [String: String]) async
        -> GitCommandResult?
    {
        try? await GitRunner(executable: git).run(args, in: neutralDirectory, env: environment, timeout: nestedTimeout)
    }

    /// The entries of a config file's bytes, listed by git from a scratch copy in `scratch` (`--file` follows no
    /// include).
    private static func listing(of bytes: Data, scratch: SDKDir, git: String) async -> [ConfigEntry]? {
        let name = ".read-\(UUID().uuidString)"
        guard scratch.createFile(name, data: bytes, mode: 0o600) else { return nil }
        defer { _ = scratch.removeEntry(name) }
        return await listing(atPath: scratch.path + "/" + name, git: git)
    }

    private static func listing(atPath path: String, git: String) async -> [ConfigEntry]? {
        guard let result = await runGit(
            ["config", "--file", path, "--null", "--list"], git, environment: isolatedConfigEnvironment),
            result.status == 0
        else { return nil }
        return parseListing(Array(result.stdout.utf8))
    }

    /// The user's system and global entries, in git's order (3.12.7; review M1). It reads the user's own files with the
    /// process's `HOME`, follows their includes and evaluates `includeIf` for this repository, and it has no profile, so
    /// it never recurses into the builder. Kept: scope `system` or `global`, from a file whose path is absolute, resolves,
    /// and lies (as named and resolved) outside every root in `excluded` (the repository's work trees, `C` and the git
    /// directory); an entry whose origin cannot be placed is not kept. Nil when the listing failed (the profile is then
    /// unavailable, as in the app).
    ///
    /// h3-sdk-fix-6-r2 (review sdk-3 F-4 (a)): the listing runs OUTSIDE the repository
    /// (`HostGitSDKVersionCache.userListing`: the package's empty folder, `GIT_DIR` the real git directory for the user's
    /// `includeIf "gitdir:…"`/`"onbranch:…"`, `GIT_COMMON_DIR` the package-owned `userListingCommon`), so git never opens
    /// `<C>/config` or a file it includes; at most `userListingTimeout` (30 s). Before, it ran as an inert query IN `C`,
    /// opened the repository's `include.path` targets (h3-sdk-fix-5-q2's residual), and a FIFO there held every profiled
    /// call of the repository for the builder's 300 s. The user's `includeIf "hasconfig:remote.*.url:…"` no longer sees
    /// the repository's remotes. The repository's own entries reach the profile only through `listing(of:)`, a `config
    /// --file` read of a copy of `<C>/config` or `config.worktree`, which follows no include; `include.*`/`includeif.*` are
    /// never carried.
    private static func userEntries(_ request: BuildRequest, excluded: [String]) async -> [ConfigEntry]? {
        guard let listingCommon = userListingCommon(root: request.root),
            let output = await HostGitSDKVersionCache.userListing(
                git: request.git, gitDirectory: request.gitDirectory, commonDirectory: request.common,
                listingCommon: listingCommon, callerEnvironment: userListingEnvironment())
        else { return nil }
        var fields = Array(output.utf8).split(separator: 0, omittingEmptySubsequences: false)
        // Only NUL-terminated fields count.
        if !fields.isEmpty { fields.removeLast() }
        var entries: [ConfigEntry] = []
        var index = 0
        while index + 2 < fields.count {
            let scope = String(decoding: fields[index], as: UTF8.self)
            let origin = String(decoding: fields[index + 1], as: UTF8.self)
            if isUsersOrigin(scope: scope, origin: origin, excluded: excluded) {
                entries += parseListing(Array(fields[index + 2]))
            }
            index += 3
        }
        return entries
    }

    /// h3-sdk-fix-6-r2: `<root>/user-listing`, the user listing's `GIT_COMMON_DIR` (`HostGitSDKVersionCache.userListing`):
    /// two empty folders, `objects` and `refs` (git takes a git directory only with both), and nothing else; git reads
    /// its `config` (absent) as the local file and writes nothing there. Made 0700 below the owner-checked root, reached
    /// with no link followed. Nil when it cannot be made.
    private static func userListingCommon(root: String) -> String? {
        guard let rootDir = SDKDir.at(root) else { return nil }
        defer { rootDir.release() }
        guard let listing = rootDir.childCreating("user-listing") else { return nil }
        defer { listing.release() }
        for name in ["objects", "refs"] where listing.kind(of: name) != .directory {
            guard listing.makeDirectory(name) || listing.kind(of: name) == .directory else { return nil }
        }
        guard listing.kind(of: "config") == .missing else { return nil }
        return listing.path
    }

    private static func isUsersOrigin(scope: String, origin: String, excluded: [String]) -> Bool {
        guard scope == "system" || scope == "global", origin.hasPrefix("file:") else { return false }
        let path = String(origin.dropFirst("file:".count))
        guard !path.isEmpty, SDKPaths.isAbsolute(path), let resolved = SDKPaths.canonical(path) else { return false }
        for candidate in [SDKPaths.lexical(path), SDKPaths.lexical(resolved)] {
            if excluded.contains(where: { SDKPaths.isInside(candidate, $0) }) { return false }
        }
        return true
    }

    /// The listing's own environment: empty (the inherited one applies), or in tests the fixture's global file.
    private static func userListingEnvironment() -> [String: String] {
        #if DEBUG
        if let path = HostGitSDKProfile.testUserGlobalConfig {
            return ["GIT_CONFIG_GLOBAL": path, "GIT_CONFIG_NOSYSTEM": "1"]
        }
        #endif
        return [:]
    }

    /// The files the listing reads by default, stamped (following links) so that a change to them refreshes `S`: the
    /// global file (`GIT_CONFIG_GLOBAL`, else `~/.gitconfig` and the XDG file) and the system file's usual places.
    /// Files they include are not watched; a refresh for any other reason picks them up.
    private static func userFilesStamp() -> String {
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in userListingEnvironment() { environment[key] = value }
        var paths: [String] = []
        if let global = environment["GIT_CONFIG_GLOBAL"], !global.isEmpty {
            paths.append(global)
        } else {
            let home = environment["HOME"] ?? NSHomeDirectory()
            let xdg = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.config"
            paths += [home + "/.gitconfig", xdg + "/git/config"]
        }
        if environment["GIT_CONFIG_NOSYSTEM"] != "1" {
            paths += [environment["GIT_CONFIG_SYSTEM"] ?? "/etc/gitconfig"]
        }
        return paths.map { SDKPaths.followedStamp($0) }.joined(separator: ",")
    }

    /// The stamps of the repository's named files, as the fast path compares them.
    private static func namedStamp(_ paths: [String]) -> String {
        paths.isEmpty ? "" : " named=" + paths.map { SDKPaths.followedStamp($0) }.joined(separator: ",")
    }

    /// The work trees and git directories of the repository a build is for, as named and resolved: the main work tree
    /// (`C`'s parent for a non-bare location), the work tree the runner's location check found (review SF1: never the
    /// agent-written `gitdir` of the admin directory), `C` and the git directory.
    private static func repositoryRoots(_ request: BuildRequest, ownDir: SDKDir?) -> (workTree: String?, all: [String]) {
        var roots = [request.common, request.gitDirectory]
        var workTree: String?
        if !request.isBare { roots.append(SDKPaths.parent(request.common)) }
        if let found = request.workTree {
            workTree = found
        } else if ownDir == nil, !request.isBare {
            workTree = SDKPaths.parent(request.common)
        }
        if let workTree { roots.append(workTree) }
        var all: [String] = []
        for root in roots {
            for form in [root, SDKPaths.canonical(root)].compactMap({ $0 }).map(SDKPaths.lexical)
            where !all.contains(where: { SDKPaths.same($0, form) }) {
                all.append(form)
            }
        }
        return (workTree, all)
    }

    // MARK: Build

    private static func build(_ request: BuildRequest) async -> BuildOutcome {
        let common = request.common
        let h8 = String(repositoryKey(common).prefix(8))
        func refused(_ refusal: HostGitSDKRefusal, _ reason: String) -> BuildOutcome {
            log("hostgit.read.profile runner=sdk repo=\(h8) event=fallback reason=\(reason) dropped=0")
            return BuildOutcome(directory: nil, requiredFilters: [], refusal: refusal)
        }
        guard SDKPaths.isAbsolute(common), SDKPaths.isAbsolute(request.root) else {
            return refused(.profileUnavailable, "path")
        }
        // The structural rule and step 5a, before every build and refresh.
        let commonDir: SDKDir
        switch SDKPaths.openCheckedCommon(common) {
        case .success(let opened): commonDir = opened
        case .failure(let refusal): return refused(refusal, "common-directory")
        }
        defer { commonDir.release() }
        // On every call, a fresh `S` included: git's own `worktree prune` removes an emptied `<C>/worktrees`, which
        // leaves `S/worktrees` dangling while `S` is still fresh by its stamp.
        ensureWorktreesDirectory(commonDir)
        let name: String?
        switch listedAdminDirectoryName(commonDirectory: common, gitDirectory: request.gitDirectory) {
        case .success(let listed): name = listed
        case .failure(let refusal): return refused(refusal, "admin-directory")
        }
        var ownDir: SDKDir?
        if let name {
            guard let worktrees = commonDir.child("worktrees") else { return refused(.profileUnavailable, "admin") }
            ownDir = worktrees.child(name)
            worktrees.release()
            guard ownDir != nil else { return refused(.profileUnavailable, "admin") }
        }
        defer { ownDir?.release() }
        let gitDir = ownDir ?? commonDir
        let infoDir = commonDir.child("info")
        defer { infoDir?.release() }

        guard let rootDir = SDKDir.at(request.root) else { return refused(.profileUnavailable, "root") }
        defer { rootDir.release() }
        guard let folder = rootDir.childCreating(repositoryKey(common)) else {
            return refused(.profileUnavailable, "root")
        }
        defer { folder.release() }
        let entryName = profileName(name)
        let profilePath = folder.path + "/" + entryName

        // The stamps that decide a refresh: the admin directory's identity (a re-created one rebuilds), the two config
        // files, `info/exclude`, and (recorded with the stamp) `S/config` as it was written.
        let adminStamp = ownDir.flatMap { $0.identity() }.map { "\($0.device):\($0.inode)" } ?? "main"
        let inputStamp = "v2 bare=\(request.isBare) filters=\(request.carriesFilters) admin=\(adminStamp)"
            + " config=\(commonDir.stamp(of: "config")) worktree=\(gitDir.stamp(of: "config.worktree"))"
            + " exclude=\(infoDir?.stamp(of: "exclude") ?? "-") user=\(userFilesStamp())"

        switch folder.kind(of: entryName) {
        case .missing:
            break
        case .directory:
            if let existing = folder.child(entryName) {
                defer { existing.release() }
                if validate(existing, common: common) {
                    if let recorded = readStamp(existing),
                        recorded.stamp
                            == inputStamp + namedStamp(recorded.namedPaths) + " s=" + existing.stamp(of: "config")
                    {
                        return BuildOutcome(
                            directory: profilePath, requiredFilters: recorded.filters, refusal: nil,
                            stagingUnavailable: recorded.stagingUnavailable)
                    }
                    sweepLeftovers(root: rootDir, folder: folder)
                    return await refresh(
                        existing, request: request, commonDir: commonDir, gitDir: gitDir, ownDir: ownDir,
                        infoDir: infoDir, folder: folder, profilePath: profilePath, inputStamp: inputStamp)
                }
            }
            // A link of `S` replaced (or `S` damaged): set aside whole and built again.
            let aside = ".stale-\(UUID().uuidString)"
            guard folder.move(entryName, to: aside) == 0 else { return refused(.profileUnavailable, "rebuild") }
            _ = folder.removeTree(aside)
            log("hostgit.profile.after runner=sdk repo=\(h8) links=rebuilt")
        default:
            guard folder.removeTree(entryName) else { return refused(.profileUnavailable, "rebuild") }
        }

        let contents: ProfileContents
        switch await compose(
            request: request, commonDir: commonDir, gitDir: gitDir, ownDir: ownDir, infoDir: infoDir, scratch: folder,
            profilePath: profilePath)
        {
        case .success(let composed): contents = composed
        case .failure(let refusal): return refused(refusal, refusal == .reftable ? "reftable" : "unwritable-entry")
        }

        let temporary = ".build-\(UUID().uuidString)"
        guard folder.makeDirectory(temporary) else { return refused(.profileUnavailable, "build-failed") }
        guard let building = folder.child(temporary) else {
            _ = folder.removeTree(temporary)
            return refused(.profileUnavailable, "build-failed")
        }
        let built = await populate(
            building, contents: contents, common: common, inputStamp: inputStamp, git: request.git)
        building.release()
        guard built else {
            _ = folder.removeTree(temporary)
            return refused(.profileUnavailable, "build-failed")
        }
        let renamed = folder.move(temporary, to: entryName)
        if renamed != 0 {
            _ = folder.removeTree(temporary)
            // Another builder won (this process or another): its `S` is validated and used.
            guard renamed == EEXIST || renamed == ENOTEMPTY, let existing = folder.child(entryName) else {
                return refused(.profileUnavailable, "build-failed")
            }
            defer { existing.release() }
            guard validate(existing, common: common) else { return refused(.profileUnavailable, "build-failed") }
            log("hostgit.read.profile runner=sdk repo=\(h8) event=joined reason=none dropped=\(contents.dropped)")
            guard let recorded = readStamp(existing) else { return refused(.profileUnavailable, "build-failed") }
            return BuildOutcome(
                directory: profilePath, requiredFilters: recorded.filters, refusal: nil,
                stagingUnavailable: recorded.stagingUnavailable)
        }
        sweep(commonDir: commonDir, folder: folder)
        sweepLeftovers(root: rootDir, folder: folder)
        log("hostgit.read.profile runner=sdk repo=\(h8) event=built reason=\(reason(contents)) dropped=\(contents.dropped)")
        return BuildOutcome(
            directory: profilePath, requiredFilters: contents.requiredFilters, refusal: nil,
            stagingUnavailable: contents.stagingUnavailable)
    }

    /// LOG13's reason: `excludes-outside-repository` when the staging verbs are unavailable, else `none`.
    private static func reason(_ contents: ProfileContents) -> String {
        contents.stagingUnavailable ? "excludes-outside-repository" : "none"
    }

    /// Everything `S` holds besides its links, from the repository's files (read through descriptors) and the user's.
    /// `.reftable` for a repository whose config names the reftable backend (h3-sdk-fix-4-p2); `.profileUnavailable`
    /// for anything else that cannot be built.
    private static func compose(
        request: BuildRequest, commonDir: SDKDir, gitDir: SDKDir, ownDir: SDKDir?, infoDir: SDKDir?, scratch: SDKDir,
        profilePath: String
    ) async -> Result<ProfileContents, HostGitSDKRefusal> {
        let unavailable = Result<ProfileContents, HostGitSDKRefusal>.failure(.profileUnavailable)
        let roots = repositoryRoots(request, ownDir: ownDir)
        let configBytes: Data
        switch commonDir.readFile("config", limit: 1 << 20) {
        case .data(let data): configBytes = data
        case .absent: configBytes = Data()
        case .refused: return unavailable
        }
        guard let repository = await listing(of: configBytes, scratch: scratch, git: request.git) else { return unavailable }
        // An extension the profile does not carry: git would refuse the repository with it and misread it without it.
        for entry in repository where section(of: entry.key) == "extensions" {
            guard carries(entry.key, fromUserFiles: false) || entry.key == "extensions.worktreeconfig" else {
                return unavailable
            }
            // h3-sdk-fix-4-p2 (review 6 R6-1, the app's M15): a repository on the reftable backend is refused with the
            // app's refusal; the value is never carried (git takes `tables.list` lines as paths it locks and deletes).
            if entry.key == "extensions.refstorage", let value = entry.value,
                Array(value.utf8) == Array("reftable".utf8)
            {
                return .failure(.reftable)
            }
            // The app's r1r6 fix 2: `refStorage` only as exactly `files`, `partialClone` never valueless or `-`-leading;
            // any other value makes the profile unavailable (never dropped: git would misread the repository without it).
            if refusedValue(key: entry.key, value: entry.value) { return unavailable }
        }
        let worktreeConfig = repository.last(where: { $0.key == "extensions.worktreeconfig" })
            .map { isTrue($0.value) } ?? false
        var worktree: [ConfigEntry] = []
        if worktreeConfig {
            switch gitDir.readFile("config.worktree", limit: 1 << 20) {
            case .absent: break
            case .refused: return unavailable
            case .data(let data):
                guard let listed = await listing(of: data, scratch: scratch, git: request.git) else { return unavailable }
                worktree = listed
            }
        }
        guard let user = await userEntries(request, excluded: roots.all) else { return unavailable }

        var config: [ConfigEntry] = [("core.bare", request.isBare ? "true" : "false")]
        var dropped = 0
        for entry in repository {
            if carries(entry.key, fromUserFiles: false) { config.append(capped(entry)) } else { dropped += 1 }
        }
        var worktreeKeys: [ConfigEntry] = []
        for entry in worktree {
            if carries(entry.key, fromUserFiles: false) { worktreeKeys.append(capped(entry)) } else { dropped += 1 }
        }
        if request.carriesFilters {
            // Seam T6 (DEBUG only): the repository's own filter definitions, for the two tests that need them.
            config += repository.filter { section(of: $0.key) == "filter" }
            worktreeKeys += worktree.filter { section(of: $0.key) == "filter" }
        }
        // The repository's own excludes and attributes files (3.12.2, the app's sources, review SF1): copied into
        // `S/info` and named by `S/config` only from (c) the very file the user's own configuration names for the same
        // key (system or global origin, outside the repository), (a) a file of the work tree the location check found,
        // read by a descriptor walk from that work tree with no link in any component, or (b) exactly
        // `<C>/info/exclude` or `<C>/info/attributes`, read through `C`'s descriptor. The value is classified lexically;
        // an agent-chosen path is never `realpath`ed. Any other value (`~user/`, `%(prefix)/`, empty, valueless,
        // elsewhere), a link on the way, a FIFO, a directory or an oversize file makes the staging verbs unavailable
        // while reads keep running. A missing file gives git no patterns, as in plain git.
        var copies: [(name: String, data: Data)] = []
        var stagingUnavailable = false
        var namedPaths: [String] = []
        let namedFiles = [("core.excludesfile", "excludes-repository"), ("core.attributesfile", "attributes-repository")]
        for (key, copyName) in namedFiles {
            guard let named = (repository + worktree).last(where: { $0.key == key }) else { continue }
            guard let value = named.value,
                let expanded = SDKPaths.expandConfigPath(value, relativeTo: roots.workTree ?? request.gitDirectory),
                !expanded.utf8.contains(0x0A)
            else {
                stagingUnavailable = true
                continue
            }
            let read: FileRead
            if let usersFile = usersOwnNamedFile(key: key, user: user, matching: expanded, roots: roots.all) {
                namedPaths.append(usersFile)
                read = SDKPaths.readNamedFile(usersFile, limit: 64 << 10)
            } else if let workTree = roots.workTree,
                let relative = HydrangeaPathBytes.relative(SDKPaths.lexical(expanded), below: SDKPaths.lexical(workTree)),
                !relative.isEmpty
            {
                // The part below the work tree by BYTES (review 10 S2-3: a `Character` count dropped the wrong bytes).
                namedPaths.append(expanded)
                read = readBelow(workTree, relative: relative)
            } else if let infoName = ["info/exclude", "info/attributes"].first(where: {
                SDKPaths.same(expanded, request.common + "/" + $0)
            }) {
                namedPaths.append(expanded)
                read = commonDir.child("info").map { info in
                    defer { info.release() }
                    return info.readFile(HydrangeaPathBytes.lastComponent(infoName), limit: 64 << 10)
                } ?? (commonDir.kind(of: "info") == .missing ? .absent : .refused)
            } else {
                stagingUnavailable = true
                continue
            }
            switch read {
            case .absent: continue
            case .refused: stagingUnavailable = true
            case .data(let data):
                copies.append((copyName, data))
                config.append((key, profilePath + "/info/" + copyName))
            }
        }
        // h3-sdk-fix-4-p2 (review 7 F1): the user's excludes and attributes files, named EXPLICITLY in `S/global`, so git
        // never falls back to `$XDG_CONFIG_HOME/git/ignore` (or `~/.config/git/…`), which it reads with
        // `GIT_CONFIG_GLOBAL` set (E4) and which nobody checked. `usersEffectiveFile` decides the path; a file inside
        // this repository (the agent's to rewrite) is not used and the staging verbs become unavailable; when the user
        // has none (or none usable) an empty file of the profile's own is named instead. Their paths are stamped, so a
        // file that appears, changes or is retargeted later refreshes `S`.
        var userFiles: [ConfigEntry] = []
        for (key, defaultName, emptyName) in [
            ("core.excludesfile", "ignore", userExcludesNoneName), ("core.attributesfile", "attributes", userAttributesNoneName),
        ] {
            let effective = usersEffectiveFile(key: key, defaultName: defaultName, user: user, roots: roots.all)
            if let stamped = effective.stamped, !namedPaths.contains(where: { SDKPaths.same($0, stamped) }) {
                namedPaths.append(stamped)
            }
            if effective.unusable { stagingUnavailable = true }
            if let path = effective.path {
                userFiles.append((key, path))
            } else {
                copies.append((emptyName, Data()))
                userFiles.append((key, profilePath + "/info/" + emptyName))
            }
        }
        // Stamped before the copies are compared again: a later change to a named file refreshes `S`.
        let namedFilesStamp = namedStamp(namedPaths)
        let includesWorktreeKeys = worktreeConfig && !worktreeKeys.isEmpty
        if includesWorktreeKeys { config.append(("include.path", worktreeKeysFileName)) }

        // `S/global` (3.12.2's `global` row, as the app builds it): the user's carried keys, without
        // `init.defaultObjectFormat` and `init.defaultRefFormat` (no-location calls only); then the user's excludes and
        // attributes files, always named (h3-sdk-fix-4-p2, above; the package's form of the app's rule, with the call's
        // repository in place of the agent-writable roots it has not).
        var global: [ConfigEntry] = []
        for entry in user {
            if entry.key == "core.excludesfile" || entry.key == "core.attributesfile" { continue }
            if entry.key == "init.defaultobjectformat" || entry.key == "init.defaultrefformat" { continue }
            if carries(entry.key, fromUserFiles: true) { global.append(entry) }
        }
        global += userFiles
        guard let configBody = configText(config), let globalBody = configText(global) else { return unavailable }
        var worktreeKeysBody: String?
        if includesWorktreeKeys {
            guard let text = configText(worktreeKeys) else { return unavailable }
            worktreeKeysBody = text
        }
        var filters: [String] = []
        if !request.carriesFilters {
            for entry in repository + worktree {
                guard let parts = KeyParts(entry.key), SDKBytes.lower(parts.section) == Array("filter".utf8),
                    let subsection = parts.subsection
                else { continue }
                let filterName = String(decoding: subsection, as: UTF8.self)
                // `lfs` is defined by the SDK's pins (empty commands, `required=false`): never marked required.
                if filterName != "lfs", !filters.contains(filterName) { filters.append(filterName) }
            }
        }
        var exclude: Data?
        if let infoDir, case .data(let data) = infoDir.readFile("exclude", limit: 64 << 10) { exclude = data }
        return .success(ProfileContents(
            config: config, configText: configBody, worktreeKeys: includesWorktreeKeys ? worktreeKeys : nil,
            worktreeKeysText: worktreeKeysBody, global: global, globalText: globalBody, exclude: exclude,
            copies: copies, requiredFilters: filters, dropped: dropped, stagingUnavailable: stagingUnavailable,
            namedPaths: namedPaths, namedStamp: namedFilesStamp))
    }

    /// The empty files `S/info` holds when the user names no usable excludes or attributes file (h3-sdk-fix-4-p2).
    private static let userExcludesNoneName = "excludes-user-none"
    private static let userAttributesNoneName = "attributes-user-none"

    /// h3-sdk-fix-4-p2 (review 7 F1): the file git would read for `key` from the user's own files: the last value among
    /// the user's system and global entries (already filtered by origin), else git's default
    /// `$XDG_CONFIG_HOME/git/<defaultName>` (`XDG_CONFIG_HOME` non-empty) or `$HOME/.config/git/<defaultName>`, as
    /// `xdg_config_home_for` builds it. `path` is the value to name in `S/global` (the user's spelling, `~/` expanded),
    /// nil when the profile's own empty file is named instead; `stamped` is the path to watch; `unusable` makes the
    /// staging verbs unavailable:
    /// - an empty value: the user switched the file off (empty file, usable);
    /// - a valueless entry (git dies on it), `~user/`, `%(prefix)/` or a relative value (git takes it below the call's
    ///   working directory, inside the repository): unusable;
    /// - no value and no `HOME`: git has no default (empty file, usable); a relative `XDG_CONFIG_HOME`: unusable;
    /// - a path inside the call's own repository (its work trees, `C`, the git directory), as named or as resolved:
    ///   not used, unusable (the agent rewrites it: an emptied list stages what the user kept out);
    /// - a path that is absent: the empty file (git reads no patterns), watched; one that exists but does not resolve
    ///   (a dangling link): unusable.
    private static func usersEffectiveFile(key: String, defaultName: String, user: [ConfigEntry], roots: [String])
        -> (path: String?, stamped: String?, unusable: Bool)
    {
        let candidate: String
        if let entry = user.last(where: { $0.key == key }) {
            guard let value = entry.value else { return (nil, nil, true) }
            if value.isEmpty { return (nil, nil, false) }
            guard let expanded = SDKPaths.expandConfigPath(value, relativeTo: nil) else { return (nil, nil, true) }
            candidate = expanded
        } else {
            guard let base = defaultConfigHome() else { return (nil, nil, false) }
            guard SDKPaths.isAbsolute(base) else { return (nil, nil, true) }
            candidate = SDKPaths.lexical(base + "/git/" + defaultName)
        }
        func insideRepository(_ path: String) -> Bool { roots.contains { SDKPaths.isInside(path, $0) } }
        if insideRepository(candidate) { return (nil, candidate, true) }
        guard let resolved = SDKPaths.canonical(candidate) else {
            return (nil, candidate, SDKPaths.kind(atPath: candidate) != .missing)
        }
        if insideRepository(SDKPaths.lexical(resolved)) { return (nil, candidate, true) }
        return (candidate, candidate, false)
    }

    /// git's base for its default user files: `XDG_CONFIG_HOME` when non-empty, else `$HOME/.config`; nil with no
    /// `HOME` (git then has none). Tests set `testConfigHome` instead of the process's environment.
    private static func defaultConfigHome() -> String? {
        #if DEBUG
        if let home = HostGitSDKProfile.testConfigHome { return home }
        #endif
        let environment = ProcessInfo.processInfo.environment
        if let xdg = environment["XDG_CONFIG_HOME"], !xdg.isEmpty { return xdg }
        guard let home = environment["HOME"] else { return nil }
        return home + "/.config"
    }

    /// Source (c) of review SF1, the app's `usersOwnNamedFile`: the resolved path of the user's own value of `key` (the
    /// last such entry among the user's system and global entries, already filtered by origin), when the repository's
    /// lexical value names it (as the user wrote it, or resolved) and it lies outside every root of the repository.
    private static func usersOwnNamedFile(
        key: String, user: [ConfigEntry], matching expanded: String, roots: [String]
    ) -> String? {
        guard let value = user.last(where: { $0.key == key })?.value,
            let usersPath = SDKPaths.expandConfigPath(value, relativeTo: nil)
        else { return nil }
        let resolved = SDKPaths.canonical(usersPath).map { SDKPaths.lexical($0) }
        guard SDKPaths.same(expanded, usersPath) || resolved.map({ SDKPaths.same(expanded, $0) }) == true else {
            return nil
        }
        let path = resolved ?? usersPath
        for form in [usersPath, path] where roots.contains(where: { SDKPaths.isInside(form, $0) }) { return nil }
        return path
    }

    /// Source (a) of review SF1: a file below the work tree the location check found, by a descriptor walk: the work tree
    /// opened by its own identity (`openRealDirectory`), each further component opened without following a link, the
    /// last read as a regular file of at most 64 KiB without following a link. An absent component is `.absent`; a link
    /// or any other kind on the way is `.refused`.
    private static func readBelow(_ workTree: String, relative: String) -> FileRead {
        // Cut at the `/` BYTE (review 10): a merged slash would make one "component" the kernel walks as two.
        let parts = HydrangeaPathBytes.nonEmptyComponents(relative)
        guard !parts.isEmpty, parts.allSatisfy({ SDKPaths.isComponent($0) }) else { return .refused }
        guard var directory = SDKPaths.openRealDirectory(workTree) else { return .refused }
        for part in parts.dropLast() {
            switch directory.kind(of: part) {
            case .missing:
                directory.release()
                return .absent
            case .directory:
                guard let next = directory.child(part) else {
                    directory.release()
                    return .refused
                }
                directory.release()
                directory = next
            default:
                directory.release()
                return .refused
            }
        }
        defer { directory.release() }
        return directory.readFile(parts[parts.count - 1], limit: 64 << 10)
    }

    /// Writes a new `S` into `directory` (the temporary sibling) and reads its config files back.
    private static func populate(
        _ directory: SDKDir, contents: ProfileContents, common: String, inputStamp: String, git: String
    ) async -> Bool {
        for child in linkedChildren where !directory.makeLink(child, target: common + "/" + child) { return false }
        guard directory.makeDirectory("info"), let info = directory.child("info") else { return false }
        defer { info.release() }
        if let exclude = contents.exclude, !info.createFile("exclude", data: exclude, mode: 0o600) { return false }
        for copy in contents.copies where !info.createFile(copy.name, data: copy.data, mode: 0o600) { return false }
        guard directory.createFile("config", data: Data(contents.configText.utf8), mode: 0o600),
            directory.createFile("global", data: Data(contents.globalText.utf8), mode: 0o600)
        else { return false }
        if let text = contents.worktreeKeysText,
            !directory.createFile(worktreeKeysFileName, data: Data(text.utf8), mode: 0o600)
        {
            return false
        }
        guard await readsBack(directory.path + "/config", contents.config, git: git),
            await readsBack(directory.path + "/global", contents.global, git: git)
        else { return false }
        if let keys = contents.worktreeKeys {
            guard await readsBack(directory.path + "/" + worktreeKeysFileName, keys, git: git) else { return false }
        }
        return writeStamp(directory, inputStamp: inputStamp, contents: contents, replacing: false)
    }

    /// A stamp changed: `config`, `global`, the included file and the copies are rewritten, each under git's lock
    /// protocol; the directory itself is never replaced while a call may use it.
    private static func refresh(
        _ profile: SDKDir, request: BuildRequest, commonDir: SDKDir, gitDir: SDKDir, ownDir: SDKDir?, infoDir: SDKDir?,
        folder: SDKDir, profilePath: String, inputStamp: String
    ) async -> BuildOutcome {
        let h8 = String(repositoryKey(request.common).prefix(8))
        let unavailable = BuildOutcome(directory: nil, requiredFilters: [], refusal: .profileUnavailable)
        let contents: ProfileContents
        switch await compose(
            request: request, commonDir: commonDir, gitDir: gitDir, ownDir: ownDir, infoDir: infoDir, scratch: folder,
            profilePath: profilePath)
        {
        case .success(let composed):
            contents = composed
        case .failure(let refusal):
            let reason = refusal == .reftable ? "reftable" : "unwritable-entry"
            log("hostgit.read.profile runner=sdk repo=\(h8) event=fallback reason=\(reason) dropped=0")
            return BuildOutcome(directory: nil, requiredFilters: [], refusal: refusal)
        }
        switch await lockedReplace(
            profile, "config", text: contents.configText, intended: contents.config, git: request.git)
        {
        case .replaced: break
        case .held:
            // git itself is writing `S/config` (a running config-writing call): a later call refreshes.
            return BuildOutcome(
                directory: profilePath, requiredFilters: contents.requiredFilters, refusal: nil,
                stagingUnavailable: contents.stagingUnavailable)
        case .failed: return unavailable
        }
        let globalReplaced = await lockedReplace(
            profile, "global", text: contents.globalText, intended: contents.global, git: request.git)
        guard globalReplaced == .replaced else { return unavailable }
        if let text = contents.worktreeKeysText, let keys = contents.worktreeKeys {
            let replaced = await lockedReplace(
                profile, worktreeKeysFileName, text: text, intended: keys, git: request.git)
            guard replaced == .replaced else { return unavailable }
        } else if profile.kind(of: worktreeKeysFileName) != .missing {
            _ = profile.removeEntry(worktreeKeysFileName)
        }
        guard let info = profile.child("info") else { return unavailable }
        defer { info.release() }
        var infoFiles: [(name: String, data: Data?)] = [("exclude", contents.exclude)]
        for copyName in ["excludes-repository", "attributes-repository", userExcludesNoneName, userAttributesNoneName] {
            infoFiles.append((copyName, contents.copies.first(where: { $0.name == copyName })?.data))
        }
        for file in infoFiles {
            if let data = file.data {
                guard info.replaceFile(file.name, data: data, mode: 0o600) else { return unavailable }
            } else if info.kind(of: file.name) != .missing {
                _ = info.removeEntry(file.name)
            }
        }
        guard writeStamp(profile, inputStamp: inputStamp, contents: contents, replacing: true) else {
            return unavailable
        }
        sweep(commonDir: commonDir, folder: folder)
        log("hostgit.read.profile runner=sdk repo=\(h8) event=refreshed reason=\(reason(contents)) "
            + "dropped=\(contents.dropped)")
        return BuildOutcome(
            directory: profilePath, requiredFilters: contents.requiredFilters, refusal: nil,
            stagingUnavailable: contents.stagingUnavailable)
    }

    /// `git worktree add` creates admin directories through `S/worktrees`, and git cannot create a directory through a
    /// dangling link: the real `<C>/worktrees` is made when absent, through the descriptor of `C` that passed step 5a,
    /// 0777 under the umask as git creates it (the app's `ensureWorktreesDirectory`). An existing entry is left alone.
    private static func ensureWorktreesDirectory(_ commonDir: SDKDir) {
        guard commonDir.kind(of: "worktrees") == .missing else { return }
        _ = commonDir.makeDirectory("worktrees", mode: 0o777)
    }

    private enum LockedReplace { case replaced, held, failed }

    /// git's lock, retried every 50 ms for up to two seconds; nil when it stayed held or could not be taken.
    private static func takeLockRetrying(_ directory: SDKDir, _ name: String) async -> SDKLock? {
        for attempt in 0...40 {
            switch directory.takeLock(name) {
            case .taken(let lock): return lock
            case .failed: return nil
            case .held:
                if attempt < 40 { try? await Task.sleep(nanoseconds: 50_000_000) }
            }
        }
        return nil
    }

    /// git's lock protocol: `<name>.lock` with `O_CREAT | O_EXCL`, written, `fsync`ed, read back, renamed onto
    /// `<name>`.
    private static func lockedReplace(
        _ directory: SDKDir, _ name: String, text: String, intended: [ConfigEntry], git: String
    ) async -> LockedReplace {
        guard let lock = await takeLockRetrying(directory, name) else {
            return directory.kind(of: name + ".lock") == .missing ? .failed : .held
        }
        guard directory.fillLock(lock, data: Data(text.utf8), modeOf: nil) else {
            directory.abandonLock(lock)
            return .failed
        }
        guard await readsBack(directory.path + "/" + name + ".lock", intended, git: git) else {
            directory.abandonLock(lock)
            return .failed
        }
        return directory.commitLock(lock) ? .replaced : .failed
    }

    private static func readsBack(_ path: String, _ intended: [ConfigEntry], git: String) async -> Bool {
        guard let listed = await listing(atPath: path, git: git) else { return false }
        return sameEntries(listed, intended)
    }

    /// The stamp file: the stamp line; `staging=<0|1> named=<k>`; `k` named-file paths; the required filters.
    private static func readStamp(_ profile: SDKDir) -> RecordedStamp? {
        guard case .data(let data) = profile.readFile(stampFileName, limit: 64 << 10) else { return nil }
        var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        guard lines.count >= 2 else { return nil }
        let stamp = lines.removeFirst()
        let header = lines.removeFirst().split(separator: " ")
        guard header.count == 2, header[0] == "staging=0" || header[0] == "staging=1", header[1].hasPrefix("named="),
            let count = Int(header[1].dropFirst("named=".count)), count >= 0, count <= lines.count
        else { return nil }
        let paths = Array(lines[0..<count])
        return RecordedStamp(
            stamp: stamp, stagingUnavailable: header[0] == "staging=1", namedPaths: paths,
            filters: lines[count...].filter { !$0.isEmpty })
    }

    /// The stamp records the inputs, the named files' stamps and `S/config`'s own stat as written, so a write by anyone
    /// else refreshes it.
    private static func writeStamp(
        _ profile: SDKDir, inputStamp: String, contents: ProfileContents, replacing: Bool
    ) -> Bool {
        let header = "staging=\(contents.stagingUnavailable ? 1 : 0) named=\(contents.namedPaths.count)"
        let lines = [inputStamp + contents.namedStamp + " s=" + profile.stamp(of: "config"), header]
            + contents.namedPaths + contents.requiredFilters
        let text = lines.joined(separator: "\n") + "\n"
        return replacing
            ? profile.replaceFile(stampFileName, data: Data(text.utf8), mode: 0o600)
            : profile.createFile(stampFileName, data: Data(text.utf8), mode: 0o600)
    }

    /// Every entry of the table of 3.12.2 by `lstat`: the links name exactly `<C>/<name>`.
    private static func validate(_ profile: SDKDir, common: String) -> Bool {
        for child in linkedChildren {
            guard profile.kind(of: child) == .link, profile.linkTarget(child) == common + "/" + child else {
                return false
            }
        }
        return profile.kind(of: "config") == .regular && profile.kind(of: "global") == .regular
            && profile.kind(of: "info") == .directory
    }

    /// Removes every `wt-<h>` of the repository's folder whose `h` is no listed admin directory's name.
    private static func sweep(commonDir: SDKDir, folder: SDKDir) {
        var wanted = Set<String>()
        if let worktrees = commonDir.child("worktrees") {
            defer { worktrees.release() }
            guard let names = worktrees.names() else { return }
            for name in names where worktrees.kind(of: name) == .directory { wanted.insert(profileName(name)) }
        } else if commonDir.kind(of: "worktrees") != .missing {
            return
        }
        for entry in folder.names() ?? []
        where entry.hasPrefix("wt-") && entry.utf8.count == 19 && !wanted.contains(entry) {
            _ = folder.removeTree(entry)
        }
    }

    /// How old a leftover must be before a build or refresh removes it (the app's `leftoverAge`, r1r6 fix 2 item 3):
    /// each of these scratch entries lives within a few nested calls of at most `nestedTimeout`; a younger one may belong
    /// to a call in flight in this process or in another process sharing the root, which shares no gate.
    private static let leftoverAge: TimeInterval = 600

    /// h3-sdk-fix-3 (the app's `sweepLeftovers`, r1r6 fix 2 item 3): the builder's own scratch entries a crash or a kill
    /// leaves behind, removed when older than `leftoverAge` by modification time (no link followed; a link is removed as
    /// an entry): in the repository's folder `P` the listings' `.read-*`, the builds' `.build-*` and the set-aside
    /// `.stale-*`; in the root the replay's `replay-*` and the runner's `listing-*` folders. Called after a build and
    /// before a refresh, under the per-`C` gate; never fails a call.
    private static func sweepLeftovers(root: SDKDir, folder: SDKDir, now: Date = Date()) {
        for (directory, prefixes) in [(folder, [".read-", ".build-", ".stale-"]), (root, ["replay-", "listing-"])] {
            for name in directory.names() ?? [] where prefixes.contains(where: { name.hasPrefix($0) }) {
                guard let modified = modificationDate(of: name, in: directory),
                    now.timeIntervalSince(modified) > leftoverAge
                else { continue }
                _ = directory.removeTree(name)
            }
        }
    }

    /// The modification time of `name` in `directory` by `lstat`, never following a link; nil when absent.
    private static func modificationDate(of name: String, in directory: SDKDir) -> Date? {
        #if os(Windows)
        let attributes = try? FileManager.default.attributesOfItem(atPath: directory.path + "/" + name)
        return attributes?[.modificationDate] as? Date
        #else
        var info = stat()
        guard fstatat(directory.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        #if canImport(Darwin)
        let time = info.st_mtimespec
        #else
        let time = info.st_mtim
        #endif
        return Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1_000_000_000)
        #endif
    }

    /// `<n>` when a `gitdir: <path>` file's content (as git reads one: trailing CR and LF dropped, no other line end,
    /// absolute) names `<directory>/worktrees/<n>` with `<n>` one component (the app's `PointerText`).
    private static func adminName(_ content: [UInt8], under directory: String) -> String? {
        var bytes = content[...]
        while let last = bytes.last, last == 0x0A || last == 0x0D { bytes = bytes.dropLast() }
        let prefix = Array("gitdir: ".utf8)
        guard bytes.starts(with: prefix), !bytes.contains(0), !bytes.contains(0x0A), !bytes.contains(0x0D),
            let path = HydrangeaPathBytes.string(Array(bytes.dropFirst(prefix.count))), path.utf8.first == 0x2F
        else { return nil }
        let target = Array(SDKPaths.lexical(path).utf8)
        let base = Array((SDKPaths.lexical(directory) + "/worktrees/").utf8)
        guard target.count > base.count, target.starts(with: base) else { return nil }
        let rest = target[base.count...]
        guard !rest.contains(UInt8(ascii: "/")) else { return nil }
        let name = String(decoding: rest, as: UTF8.self)
        return SDKPaths.isComponent(name) ? name : nil
    }

    /// git's `copy_filtered_worktree_config` (`builtin/worktree.c`, v2.56.1), as the app's `WorktreeConfigCopy` makes it,
    /// because git through the profile never sees `extensions.worktreeConfig`. Synchronous, pure Swift, by descriptors.
    private static func copyWorktreeConfig(common: String, profile: String, name: String, worktreePath: String) {
        guard case .success(let commonDir) = SDKPaths.openCheckedCommon(common) else { return }
        defer { commonDir.release() }
        // git copies only when `extensions.worktreeConfig` is true in the repository's config.
        guard case .data(let config) = commonDir.readFile("config", limit: 1 << 20),
            let parsedConfig = SDKConfigFileText([UInt8](config)), parsedConfig.worktreeConfigEnabled
        else { return }
        guard let worktrees = commonDir.child("worktrees") else { return }
        defer { worktrees.release() }
        // The calling git directory's own file: `<T>/config.worktree` for a linked worktree's `S`, `<C>/config.worktree`
        // for the main checkout's.
        let profileEntry = String(decoding: SDKPaths.lastName(profile), as: UTF8.self)
        var callerDir: SDKDir?
        if profileEntry != "main" {
            guard let caller = worktrees.names()?.sorted().first(where: { profileName($0) == profileEntry }) else {
                return
            }
            callerDir = worktrees.child(caller)
            guard callerDir != nil else { return }
        }
        defer { callerDir?.release() }
        // git copies only an existing file.
        guard case .data(let source) = (callerDir ?? commonDir).readFile("config.worktree", limit: 1 << 20),
            let parsedSource = SDKConfigFileText([UInt8](source))
        else { return }
        // Only into the admin directory whose `gitdir` names the path the call passed.
        guard let admin = worktrees.child(name) else { return }
        defer { admin.release() }
        let dotGit = worktreePath + "/.git"
        guard let named = SDKPaths.namedPath(in: admin, file: "gitdir"),
            SDKPaths.same(named, dotGit) || SDKPaths.same(named, SDKPaths.canonicalForComparison(dotGit))
        else { return }
        if !admin.replaceFile("config.worktree", data: Data(parsedSource.filteredForNewWorktree()), mode: 0o644) {
            log("hostgit.profile.after runner=sdk repo=\(String(repositoryKey(common).prefix(8))) worktreeConfig=failed")
        }
    }
}

// MARK: - Keys and bytes

private enum SDKBytes {
    static func lower(_ bytes: [UInt8]) -> [UInt8] {
        bytes.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }
    }

    /// Two value lists equal byte for byte, a valueless entry matching only a valueless one.
    static func sameValues(_ left: [String?], _ right: [String?]) -> Bool {
        guard left.count == right.count else { return false }
        for (a, b) in zip(left, right) {
            switch (a, b) {
            case (nil, nil): continue
            case (let x?, let y?): if Array(x.utf8) != Array(y.utf8) { return false }
            default: return false
            }
        }
        return true
    }
}

/// The app's `ConfigFileText` (`Sources/NucleicCore/Git/HostGitProfile.swift`), ported verbatim (review S4): a git config
/// file parsed as git's `config.c` reads one, keeping where each entry lies so that entries can be dropped from the text.
/// Used for two reads only: `extensions.worktreeConfig`, and the `config.worktree` copy's filter.
private struct SDKConfigFileText {
    struct Entry {
        let section: [UInt8]          // folded
        let subsection: [UInt8]?
        let name: [UInt8]             // folded
        let value: [UInt8]?           // nil: no `=`
        let firstLine: Int
        let lastLine: Int
        /// The bytes of `firstLine` up to and including the `]` of a header the entry follows on that line.
        let headerPrefix: [UInt8]?
    }

    let lines: [[UInt8]]              // each with its own line end
    let entries: [Entry]

    init?(_ bytes: [UInt8]) {
        var lines: [[UInt8]] = []
        var start = 0
        for (index, byte) in bytes.enumerated() where byte == 0x0A {
            lines.append(Array(bytes[start...index]))
            start = index + 1
        }
        if start < bytes.count { lines.append(Array(bytes[start...])) }
        var parser = SDKConfigParser(bytes)
        guard let entries = parser.parseAll() else { return nil }
        self.lines = lines
        self.entries = entries
    }

    private func entries(section: String, name: String) -> [Entry] {
        let section = Array(section.utf8)
        let name = Array(name.utf8)
        return entries.filter { $0.section == section && $0.subsection == nil && $0.name == name }
    }

    var worktreeConfigEnabled: Bool {
        guard let last = entries(section: "extensions", name: "worktreeconfig").last else { return false }
        return Self.boolValue(last.value) == true
    }

    /// git's filter: when `core.bare` is true, the `core.bare` entries whose value matches git's value pattern `true`
    /// (a substring; a valueless entry never matches) go; every `core.worktree` goes.
    func filteredForNewWorktree() -> [UInt8] {
        var dropped: [Entry] = []
        let bare = entries(section: "core", name: "bare")
        if let last = bare.last, Self.boolValue(last.value) == true {
            let pattern = Array("true".utf8)
            dropped += bare.filter { entry in
                guard let value = entry.value, value.count >= pattern.count else { return false }
                return (0...(value.count - pattern.count)).contains {
                    Array(value[$0..<($0 + pattern.count)]) == pattern
                }
            }
        }
        dropped += entries(section: "core", name: "worktree")
        var output: [UInt8] = []
        for (index, line) in lines.enumerated() {
            if let entry = dropped.first(where: { $0.firstLine <= index && index <= $0.lastLine }) {
                if index == entry.firstLine, let header = entry.headerPrefix {
                    output += header + [0x0A]
                }
                continue
            }
            output += line
        }
        return output
    }

    /// git's boolean: no value, `true`, `yes`, `on` or a non-zero integer is true; `false`, `no`, `off`, empty or zero
    /// is false; anything else is nil (git would refuse the file).
    static func boolValue(_ value: [UInt8]?) -> Bool? {
        guard let value else { return true }
        let text = String(decoding: SDKBytes.lower(value), as: UTF8.self)
        switch text {
        case "true", "yes", "on": return true
        case "false", "no", "off", "": return false
        default: return Int(text).map { $0 != 0 }
        }
    }
}

/// The app's `ConfigParser`, ported verbatim: sections (`[s]`, `[s "sub"]`, the legacy `[s.sub]`), entries, quoting,
/// escapes, continuation lines and comments, as `config.c` parses them; nil for anything git would refuse.
private struct SDKConfigParser {
    private let bytes: [UInt8]
    private var position = 0
    private var line = 0
    private var lineStart = 0
    private var section: [UInt8] = []
    private var subsection: [UInt8]?
    private var headerLine = -1
    private var headerEnd = 0

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    /// The next byte, with CR LF read as LF (as git does).
    private func peek() -> UInt8? {
        guard position < bytes.count else { return nil }
        if bytes[position] == 0x0D, position + 1 < bytes.count, bytes[position + 1] == 0x0A { return 0x0A }
        return bytes[position]
    }

    private mutating func next() -> UInt8? {
        guard let byte = peek() else { return nil }
        position += (bytes[position] == 0x0D && byte == 0x0A) ? 2 : 1
        if byte == 0x0A {
            line += 1
            lineStart = position
        }
        return byte
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0B || byte == 0x0C || byte == 0x0D
    }

    private static func isAlpha(_ byte: UInt8) -> Bool {
        (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }

    private static func isAlnum(_ byte: UInt8) -> Bool {
        isAlpha(byte) || (0x30...0x39).contains(byte)
    }

    /// Up to the line end, which is left for the caller.
    private mutating func skipComment() {
        while let byte = peek(), byte != 0x0A { _ = next() }
    }

    mutating func parseAll() -> [SDKConfigFileText.Entry]? {
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { position = 3 }   // a UTF-8 byte order mark, as git skips it
        var entries: [SDKConfigFileText.Entry] = []
        while let byte = peek() {
            if Self.isSpace(byte) {
                _ = next()
            } else if byte == UInt8(ascii: "#") || byte == UInt8(ascii: ";") {
                skipComment()
            } else if byte == UInt8(ascii: "[") {
                guard parseHeader() else { return nil }
            } else if Self.isAlpha(byte) {
                guard let entry = parseEntry() else { return nil }
                entries.append(entry)
            } else {
                return nil
            }
        }
        return entries
    }

    private mutating func parseHeader() -> Bool {
        _ = next()   // `[`
        var name: [UInt8] = []
        while let byte = peek(), Self.isAlnum(byte) || byte == UInt8(ascii: "-") || byte == UInt8(ascii: ".") {
            name.append(byte)
            _ = next()
        }
        guard let byte = peek() else { return false }
        if byte == UInt8(ascii: "]") {
            _ = next()
            if let dot = name.firstIndex(of: UInt8(ascii: ".")) {
                // The legacy `[section.sub]`: git folds the subsection too.
                section = SDKBytes.lower(Array(name[..<dot]))
                subsection = SDKBytes.lower(Array(name[(dot + 1)...]))
            } else {
                section = SDKBytes.lower(name)
                subsection = nil
            }
        } else if byte == 0x20 || byte == 0x09 {
            guard !name.contains(UInt8(ascii: ".")) else { return false }
            while let space = peek(), space == 0x20 || space == 0x09 { _ = next() }
            guard next() == UInt8(ascii: "\"") else { return false }
            var sub: [UInt8] = []
            while true {
                guard let character = next(), character != 0x0A else { return false }
                if character == UInt8(ascii: "\"") { break }
                if character == UInt8(ascii: "\\") {
                    guard let escaped = next(), escaped != 0x0A else { return false }
                    sub.append(escaped)
                } else {
                    sub.append(character)
                }
            }
            guard next() == UInt8(ascii: "]") else { return false }
            section = SDKBytes.lower(name)
            subsection = sub
        } else {
            return false
        }
        guard !section.isEmpty else { return false }
        headerLine = line
        headerEnd = position
        return true
    }

    private mutating func parseEntry() -> SDKConfigFileText.Entry? {
        guard !section.isEmpty else { return nil }
        let firstLine = line
        let headerPrefix: [UInt8]? = firstLine == headerLine ? Array(bytes[lineStart..<headerEnd]) : nil
        var name: [UInt8] = []
        while let byte = peek(), Self.isAlnum(byte) || byte == UInt8(ascii: "-") {
            name.append(byte)
            _ = next()
        }
        while let byte = peek(), byte == 0x20 || byte == 0x09 { _ = next() }
        var value: [UInt8]?
        var lastLine = line
        if let byte = peek(), byte == UInt8(ascii: "=") {
            _ = next()
            guard let parsed = parseValue() else { return nil }
            value = parsed.value
            lastLine = parsed.lastLine
        } else if let byte = peek() {
            if byte == UInt8(ascii: "#") || byte == UInt8(ascii: ";") {
                skipComment()
            } else if byte != 0x0A {
                return nil
            }
            lastLine = line
            _ = next()
        }
        return SDKConfigFileText.Entry(
            section: section, subsection: subsection, name: SDKBytes.lower(name), value: value,
            firstLine: firstLine, lastLine: lastLine, headerPrefix: headerPrefix)
    }

    /// git's `parse_value`: leading space skipped, inner runs kept, trailing space dropped, `"` toggles quoting, `\`
    /// escapes `\\`, `"`, `n`, `t`, `b` and a line end (a continuation); a comment ends the value outside quotes.
    private mutating func parseValue() -> (value: [UInt8], lastLine: Int)? {
        var value: [UInt8] = []
        var pendingSpace = 0
        var quoted = false
        while true {
            let lastLine = line
            guard let byte = next() else {
                return quoted ? nil : (value, lastLine)
            }
            if byte == 0x0A {
                return quoted ? nil : (value, lastLine)
            }
            if !quoted && (byte == UInt8(ascii: "#") || byte == UInt8(ascii: ";")) {
                skipComment()
                let end = line
                _ = next()
                return (value, end)
            }
            if !quoted && Self.isSpace(byte) {
                if !value.isEmpty { pendingSpace += 1 }
                continue
            }
            value += [UInt8](repeating: 0x20, count: pendingSpace)
            pendingSpace = 0
            if byte == UInt8(ascii: "\\") {
                guard let escaped = next() else { return nil }
                switch escaped {
                case 0x0A: continue
                case UInt8(ascii: "t"): value.append(0x09)
                case UInt8(ascii: "b"): value.append(0x08)
                case UInt8(ascii: "n"): value.append(0x0A)
                case UInt8(ascii: "\\"), UInt8(ascii: "\""): value.append(escaped)
                default: return nil
                }
                continue
            }
            if byte == UInt8(ascii: "\"") {
                quoted.toggle()
                continue
            }
            value.append(byte)
        }
    }
}

/// `section[.subsection].name` as `git config --null --list` prints it: the section before the first dot, the name after
/// the last, anything between (dots included, possibly empty) the subsection.
/// The app's `RefusedForms` (`Sources/NucleicCore/Git/HostGitProfile.swift`), ported for `refusedArgument`
/// (h3-sdk-fix-3): a fixed table, a result never holds a caller's byte.
private enum SDKRefusedForms {
    static let branchMove = "branch --move"
    static let branchLowerM = "branch -m"
    static let branchUpperM = "branch -M"
    static let worktreePrune = "worktree prune"
    static let worktreeRepair = "worktree repair"
    static let worktreeRemove = "worktree remove without --force"
    static let rmWithoutForce = "rm without --force"
    static let submodule = "submodule"
    static let sparseCheckout = "sparse-checkout"
    static let bisectRun = "bisect run"
    private static let sequencerActions = ["--continue", "--skip", "--edit-todo"]

    static func positionals(_ arguments: [String]) -> [String] {
        var result: [String] = []
        var afterDashes = false
        for argument in arguments {
            if afterDashes || !argument.hasPrefix("-") || argument == "-" {
                result.append(argument)
            } else if argument == "--" {
                afterDashes = true
            }
        }
        return result
    }

    /// `rm` without `-f` or `--force` (or a prefix of it git accepts) before `--`.
    static func rm(_ rest: [String]) -> String? {
        for argument in rest {
            if argument == "--" { break }
            if argument.hasPrefix("--") {
                let name = String(argument.prefix { $0 != "=" })
                if name.count >= 3, "--force".hasPrefix(name) { return nil }
            } else if argument.hasPrefix("-"), argument.count > 1, argument.dropFirst().contains("f") {
                return nil
            }
        }
        return rmWithoutForce
    }

    /// Any prefix (at least three characters with the dashes) of `--continue`, `--skip` or `--edit-todo` before `--` or
    /// `--end-of-options`, except `--edit`, which `cherry-pick` and `revert` take exactly as their own option.
    static func sequencerAction(_ verb: String, _ rest: [String]) -> String? {
        let exact: Set<String> = verb == "cherry-pick" || verb == "revert" ? ["--edit"] : []
        for argument in rest {
            if argument == "--" || argument == "--end-of-options" { break }
            guard argument.hasPrefix("--"), argument.count > 2 else { continue }
            let name = String(argument.prefix { $0 != "=" })
            guard name.count > 2, !exact.contains(name) else { continue }
            if let action = sequencerActions.first(where: { $0.hasPrefix(name) }) { return verb + " " + action }
        }
        return nil
    }

    /// `merge` or `rebase` with a strategy: `-s <name>`, `-s<name>`, `--strategy[=]<name>` or a prefix of it; the values
    /// of the options that take one are skipped.
    static func strategy(_ verb: String, _ rest: [String]) -> String? {
        let valueShort: Set<Character> = verb == "merge" ? ["m", "F", "X"] : ["x", "X", "C"]
        let valueLong: Set<String> = verb == "merge"
            ? ["--message", "--file", "--strategy-option", "--into-name"]
            : ["--onto", "--exec", "--strategy-option", "--whitespace"]
        let refused = verb == "merge" ? "merge --strategy" : "rebase --strategy"
        var index = 0
        while index < rest.count {
            let argument = rest[index]
            index += 1
            if argument == "--" { break }
            if argument.hasPrefix("--") {
                let name = String(argument.prefix { $0 != "=" })
                if name == "--strategy" || (name.count >= 5 && "--strategy".hasPrefix(name)) { return refused }
                if valueLong.contains(name) && !argument.contains("=") { index += 1 }
            } else if argument.hasPrefix("-"), argument.count > 1 {
                let letters = Array(argument.dropFirst())
                for (offset, letter) in letters.enumerated() {
                    if letter == "s" { return refused }
                    if letter == "S" { break }
                    if valueShort.contains(letter) {
                        if offset == letters.count - 1 { index += 1 }
                        break
                    }
                }
            }
        }
        return nil
    }

    private static let branchValueOptions: Set<String> = [
        "--set-upstream-to", "--contains", "--no-contains", "--merged", "--no-merged", "--points-at", "--sort",
        "--format",
    ]

    static func branch(_ rest: [String]) -> String? {
        var index = 0
        while index < rest.count {
            let argument = rest[index]
            index += 1
            if argument == "--" { break }
            if argument.hasPrefix("--") {
                let name = String(argument.prefix { $0 != "=" })
                if name.count >= 4, "--move".hasPrefix(name) { return branchMove }
                if branchValueOptions.contains(name) && !argument.contains("=") { index += 1 }
            } else if argument.hasPrefix("-"), argument.count > 1 {
                let flags = Array(argument.dropFirst())
                for (offset, flag) in flags.enumerated() {
                    if flag == "m" { return branchLowerM }
                    if flag == "M" { return branchUpperM }
                    if flag == "u" {
                        if offset == flags.count - 1 { index += 1 }
                        break
                    }
                }
            }
        }
        return nil
    }

    static func worktree(_ rest: [String]) -> String? {
        guard let subIndex = rest.firstIndex(where: { !$0.hasPrefix("-") }) else { return nil }
        switch rest[subIndex] {
        case "prune":
            return worktreePrune
        case "repair":
            return worktreeRepair
        case "remove":
            for argument in rest[(subIndex + 1)...] {
                if argument == "--" { break }
                if argument.hasPrefix("--") {
                    let name = String(argument.prefix { $0 != "=" })
                    if name.count >= 4, "--force".hasPrefix(name) { return nil }
                } else if argument.hasPrefix("-"), argument.count > 1, argument.dropFirst().allSatisfy({ $0 == "f" }) {
                    return nil
                }
            }
            return worktreeRemove
        default:
            return nil
        }
    }

    /// The `flags` entry an option of `rest` is, or abbreviates (four characters at least); the values of `-m`,
    /// `--message`, `-F` and `--file` are skipped; nothing after `--` is looked at.
    static func shallowFlag(_ rest: [String], flags: [String]) -> String? {
        var index = 0
        while index < rest.count {
            let argument = rest[index]
            index += 1
            if argument == "--" { break }
            if argument == "-m" || argument == "--message" || argument == "-F" || argument == "--file" {
                index += 1
                continue
            }
            guard argument.hasPrefix("--") else { continue }
            let name = String(argument.prefix { $0 != "=" })
            if let exact = flags.first(where: { $0 == name }) { return exact }
            if name.count >= 4, let abbreviated = flags.first(where: { $0.hasPrefix(name) }) { return abbreviated }
        }
        return nil
    }
}

private struct KeyParts {
    let section: [UInt8]
    let subsection: [UInt8]?
    let name: [UInt8]

    init?(_ key: String) {
        let bytes = Array(key.utf8)
        guard let first = bytes.firstIndex(of: UInt8(ascii: ".")), let last = bytes.lastIndex(of: UInt8(ascii: "."))
        else { return nil }
        section = Array(bytes[0..<first])
        name = Array(bytes[(last + 1)...])
        subsection = first == last ? nil : Array(bytes[(first + 1)..<last])
    }

    /// git's syntax can hold it: section `[A-Za-z0-9-]+`, name `[A-Za-z][A-Za-z0-9-]*`, no newline or NUL in the
    /// subsection.
    var isWritable: Bool {
        func isLetter(_ byte: UInt8) -> Bool { (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) }
        func isNameByte(_ byte: UInt8) -> Bool {
            isLetter(byte) || (0x30...0x39).contains(byte) || byte == UInt8(ascii: "-")
        }
        guard !section.isEmpty, section.allSatisfy(isNameByte), let head = name.first, isLetter(head),
            name.allSatisfy(isNameByte)
        else { return false }
        if let subsection, subsection.contains(0) || subsection.contains(0x0A) { return false }
        return true
    }
}

/// A pattern in one of the matcher's five forms (3.12.2): `s.n`, `s.*`, `s.X.n` (`X` `*` or a literal, `n` a literal
/// or `*`), `s.**`, `s.X.**`.
private struct PatternParts {
    enum Form {
        case name([UInt8])
        case anyNameNoSubsection
        case wholeSection
        /// nil subsection: any; nil name: any.
        case subsection([UInt8]?, [UInt8]?)
        /// nil: any subsection.
        case subtree([UInt8]?)
    }

    let section: [UInt8]
    let form: Form

    init?(_ pattern: String) {
        let bytes = Array(pattern.utf8)
        guard let first = bytes.firstIndex(of: UInt8(ascii: ".")) else { return nil }
        section = Array(bytes[0..<first])
        let rest = Array(bytes[(first + 1)...])
        let star = Array("*".utf8)
        let stars = Array("**".utf8)
        if rest == star {
            form = .anyNameNoSubsection
        } else if rest == stars {
            form = .wholeSection
        } else if let last = rest.lastIndex(of: UInt8(ascii: ".")) {
            let middle = Array(rest[0..<last])
            let tail = Array(rest[(last + 1)...])
            let literal: [UInt8]? = middle == star ? nil : middle
            if tail == stars {
                form = .subtree(literal)
            } else {
                form = .subsection(literal, tail == star ? nil : tail)
            }
        } else {
            form = .name(rest)
        }
    }
}

// MARK: - Descriptor layer (POSIX; Foundation by path on Windows, H3-D115)

private enum EntryKind: Equatable { case missing, directory, regular, link, other }

private struct EntryIdentity: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
}

private enum FileRead {
    case absent
    case refused
    case data(Data)
}

/// A held `<name>.lock` (git's lock protocol).
private struct SDKLock {
    let name: String
    #if !os(Windows)
    let descriptor: Int32
    #endif
}

private enum LockAttempt {
    case taken(SDKLock)
    case held
    case failed
}

/// h3-sdk-fix-4-p2 (review 10): every test here of "one component", "inside" or "the same name" works on BYTES, through
/// `HydrangeaPathBytes` (HydrangeaProtocol, which HydrangeaCore depends on) or the few byte helpers below. A `/` merges
/// into one grapheme cluster with a combining mark after it or a Prepend code point before it, so a `Character`-level
/// `contains("/")`, `split` or `hasPrefix` misses slashes the kernel walks through; corelibs Foundation's `NSString`
/// path API cuts at clusters on Linux; `==` takes two normal forms of a name as one.
private enum SDKPaths {
    #if os(Windows)
    static func isAbsolute(_ path: String) -> Bool { (path as NSString).isAbsolutePath }
    #else
    /// A leading `/` byte (`NSString.isAbsolutePath` also takes `~…`, which nothing here expands).
    static func isAbsolute(_ path: String) -> Bool { path.utf8.first == HydrangeaPathBytes.slash }
    #endif

    /// One path component, by bytes: not empty, not `.` or `..`, no `/` byte and no NUL (`HydrangeaPathBytes`).
    static func isComponent(_ name: String) -> Bool {
        guard HydrangeaPathBytes.isComponent(name) else { return false }
        #if os(Windows)
        if name.utf8.contains(0x5C) { return false }
        #endif
        return true
    }

    /// `path` standardised lexically: no `.`, `..` or empty components; nothing resolved. Cut at the `/` byte; a `..`
    /// at the top is dropped, as before (git's own paths never climb above `/`).
    static func lexical(_ path: String) -> String {
        #if os(Windows)
        return (path as NSString).standardizingPath
        #else
        let bytes = Array(path.utf8)
        var parts: [ArraySlice<UInt8>] = []
        for component in bytes.split(separator: HydrangeaPathBytes.slash, omittingEmptySubsequences: true) {
            if component.elementsEqual([0x2E]) { continue }
            if component.elementsEqual([0x2E, 0x2E]) {
                if !parts.isEmpty { parts.removeLast() }
                continue
            }
            parts.append(component)
        }
        var result: [UInt8] = bytes.first == HydrangeaPathBytes.slash ? [HydrangeaPathBytes.slash] : []
        for (index, part) in parts.enumerated() {
            if index > 0 { result.append(HydrangeaPathBytes.slash) }
            result.append(contentsOf: part)
        }
        return String(decoding: result, as: UTF8.self)
        #endif
    }

    static func same(_ left: String, _ right: String) -> Bool {
        HydrangeaPathBytes.same(lexical(left), lexical(right))
    }

    /// The last non-empty piece of `path` between `/` bytes, as bytes.
    static func lastName(_ path: String) -> [UInt8] {
        Array(HydrangeaPathBytes.lastComponent(path).utf8)
    }

    /// `path` (made lexical) without its last piece: `/` for a path of one piece, "" for a relative one.
    static func parent(_ path: String) -> String {
        let clean = lexical(path)
        guard clean != "/" else { return "/" }
        return HydrangeaPathBytes.parent(clean) ?? ""
    }

    /// `bytes` with ASCII white space (space, tab, CR, LF) trimmed at both ends, as a `String`; nil when not UTF-8.
    static func trimmedText(_ bytes: [UInt8]) -> String? {
        let space: Set<UInt8> = [0x20, 0x09, 0x0D, 0x0A]
        guard let start = bytes.firstIndex(where: { !space.contains($0) }) else { return "" }
        let end = bytes.lastIndex(where: { !space.contains($0) }) ?? start
        return HydrangeaPathBytes.string(Array(bytes[start...end]))
    }

    /// What follows `prefix` (compared as bytes) in `text`, spaces and tabs after it dropped; nil without the prefix.
    static func afterPrefix(_ text: String, _ prefix: String) -> String? {
        guard text.utf8.starts(with: prefix.utf8) else { return nil }
        let rest = text.utf8.dropFirst(prefix.utf8.count).drop { $0 == 0x20 || $0 == 0x09 }
        return String(decoding: rest, as: UTF8.self)
    }

    /// `realpath`, for comparison and for the root; nil when the path does not resolve, or when what it resolves to is
    /// not UTF-8 (a link's target on Linux: decoding would give U+FFFD, a name that does not exist).
    static func canonical(_ path: String) -> String? {
        #if os(Windows)
        return FileManager.default.fileExists(atPath: path)
            ? URL(fileURLWithPath: path).resolvingSymlinksInPath().path : nil
        #else
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        let bytes = UnsafeRawBufferPointer(start: UnsafeRawPointer(resolved), count: Int(strlen(resolved)))
        return HydrangeaPathBytes.string(Array(bytes))
        #endif
    }

    /// The longest existing prefix resolved, the rest appended: a gone path compared with one git wrote resolved.
    static func canonicalForComparison(_ path: String) -> String {
        var existing = lexical(path)
        var missing: [String] = []
        while canonical(existing) == nil, existing != "/", !existing.isEmpty {
            missing.insert(String(decoding: lastName(existing), as: UTF8.self), at: 0)
            existing = parent(existing)
        }
        var resolved = canonical(existing) ?? existing
        for component in missing { resolved = resolved == "/" ? "/" + component : resolved + "/" + component }
        return lexical(resolved)
    }

    /// The app's `ProfilePaths.expand`: `~` and `~/` against `HOME`; an absolute path as it is; a relative one against
    /// `base`; nil for `~user`, `%(prefix)`, an empty value, or a relative path with no base.
    static func expandConfigPath(_ value: String, relativeTo base: String?) -> String? {
        // The prefixes are compared as bytes (review 10: `"~/\u{301}x".hasPrefix("~/")` is false for Swift).
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty, !bytes.starts(with: Array("%(".utf8)) else { return nil }
        if bytes == [0x7E] || bytes.starts(with: [0x7E, 0x2F]) {
            let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
            return lexical(home + String(decoding: bytes.dropFirst(), as: UTF8.self))
        }
        if bytes.first == 0x7E { return nil }
        if isAbsolute(value) { return lexical(value) }
        guard let base else { return nil }
        return lexical(base + "/" + value)
    }

    /// Whole components, as bytes; a path is inside itself and everything is inside `/`.
    static func isInside(_ path: String, _ root: String) -> Bool {
        HydrangeaPathBytes.isInside(lexical(path), lexical(root))
    }

    /// Device, inode, size and modification time of `path`, links followed; `-` when it does not resolve.
    static func followedStamp(_ path: String) -> String {
        #if os(Windows)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return "-" }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size):\(modified)"
        #else
        var info = stat()
        guard stat(path, &info) == 0 else { return "-" }
        #if canImport(Darwin)
        let modified = "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
        #else
        let modified = "\(info.st_mtim.tv_sec).\(info.st_mtim.tv_nsec)"
        #endif
        return "\(UInt64(truncatingIfNeeded: info.st_dev)):\(UInt64(truncatingIfNeeded: info.st_ino))"
            + ":\(Int64(info.st_size)):\(modified)"
        #endif
    }

    /// The path named by a small file in `directory` (`gitdir`, `commondir`), resolved against the directory's path
    /// when relative; nil when the file is not a regular file of at most 4096 bytes or is empty.
    static func namedPath(in directory: SDKDir, file: String) -> String? {
        // ASCII white space trimmed as bytes; a file that is not UTF-8 names nothing (h3-sdk-fix-4-p2, review 10).
        guard case .data(let data) = directory.readFile(file, limit: 4096), let text = trimmedText([UInt8](data)),
            !text.isEmpty
        else { return nil }
        return isAbsolute(text) ? lexical(text) : lexical(directory.path + "/" + text)
    }

    /// The structural rule for a common directory (3.5.3): absolute, `realpath(C) == C`, a real directory with no
    /// `commondir` entry; then step 5a over its children.
    static func openCheckedCommon(_ common: String) -> Result<SDKDir, HostGitSDKRefusal> {
        guard isAbsolute(common), let resolved = canonical(common), same(resolved, common),
            let directory = SDKDir.at(common)
        else { return .failure(.pointerMismatch) }
        guard directory.kind(of: "commondir") == .missing else {
            directory.release()
            return .failure(.pointerMismatch)
        }
        guard childrenPassStep5a(directory) else {
            directory.release()
            return .failure(.linkBelowRoot)
        }
        return .success(directory)
    }

    /// 3.5.1 step 5a: each child absent or a real directory / regular file; `HEAD` must exist.
    static func childrenPassStep5a(_ common: SDKDir) -> Bool {
        for name in ["objects", "refs", "logs", "worktrees", "rr-cache", "lfs", "reftable", "info"] {
            let kind = common.kind(of: name)
            guard kind == .missing || kind == .directory else { return false }
        }
        for name in ["packed-refs", "shallow", "config"] {
            let kind = common.kind(of: name)
            guard kind == .missing || kind == .regular else { return false }
        }
        return common.kind(of: "HEAD") == .regular
    }

    /// A usable root: created 0700 when absent, a real directory owned by the process's user (made 0700), canonical.
    static func usableRoot(_ path: String) -> String? {
        let root = lexical(path)
        #if os(Windows)
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        guard kind(atPath: root) == .directory else { return nil }
        return root
        #else
        var status = stat()
        if lstat(root, &status) != 0 {
            guard errno == ENOENT else { return nil }
            try? FileManager.default.createDirectory(
                atPath: (root as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            guard mkdir(root, 0o700) == 0 || errno == EEXIST, lstat(root, &status) == 0 else { return nil }
        }
        guard (status.st_mode & S_IFMT) == S_IFDIR, status.st_uid == geteuid() else { return nil }
        if (status.st_mode & 0o077) != 0 {
            guard chmod(root, 0o700) == 0 else { return nil }
        }
        return canonical(root)
        #endif
    }

    static func kind(atPath path: String) -> EntryKind {
        #if os(Windows)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return .missing }
        return SDKDir.kind(attributes)
        #else
        var status = stat()
        guard lstat(path, &status) == 0 else { return errno == ENOENT ? .missing : .other }
        return SDKDir.kind(status)
        #endif
    }

    static func identity(atPath path: String) -> EntryIdentity? {
        #if os(Windows)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return SDKDir.identity(attributes)
        #else
        var status = stat()
        guard lstat(path, &status) == 0 else { return nil }
        return EntryIdentity(
            device: UInt64(truncatingIfNeeded: status.st_dev), inode: UInt64(truncatingIfNeeded: status.st_ino))
        #endif
    }

    /// The SDK's link-free walk for one path: `path` a real directory, opened `O_NOFOLLOW` below its parent's
    /// `realpath`, with the identity its `lstat` gave.
    static func openRealDirectory(_ path: String) -> SDKDir? {
        guard kind(atPath: path) == .directory, let expected = identity(atPath: path),
            let resolvedParent = canonical(SDKPaths.parent(path)),
            let parentDir = SDKDir.at(resolvedParent)
        else { return nil }
        defer { parentDir.release() }
        guard let opened = parentDir.child(String(decoding: lastName(path), as: UTF8.self)) else { return nil }
        guard opened.identity() == expected else {
            opened.release()
            return nil
        }
        return opened
    }

    /// A regular file of at most `limit` bytes at `path`, its last component not followed.
    static func readNamedFile(_ path: String, limit: Int) -> FileRead {
        let parentPath = SDKPaths.parent(path)
        guard let directory = SDKDir.at(canonical(parentPath) ?? parentPath) else {
            return kind(atPath: parentPath) == .missing ? .absent : .refused
        }
        defer { directory.release() }
        return directory.readFile(String(decoding: lastName(path), as: UTF8.self), limit: limit)
    }

    #if !os(Windows)
    static func writeAll(_ descriptor: Int32, _ data: Data) -> Bool {
        let bytes = [UInt8](data)
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { buffer in
                write(descriptor, buffer.baseAddress! + offset, bytes.count - offset)
            }
            if written < 0 {
                if errno == EINTR { continue }
                return false
            }
            offset += written
        }
        return true
    }
    #endif
}

#if !os(Windows)

/// A directory opened `O_DIRECTORY | O_NOFOLLOW`; every operation is relative to its descriptor and opens or removes
/// entries without following a link. `path` is informational (and what git is given for files inside it). The owner
/// calls `release()` on every path.
private struct SDKDir {
    let descriptor: Int32
    let path: String

    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    static func at(_ path: String) -> SDKDir? {
        let opened = open(path, directoryFlags)
        return opened >= 0 ? SDKDir(descriptor: opened, path: SDKPaths.lexical(path)) : nil
    }

    static func kind(_ status: stat) -> EntryKind {
        switch status.st_mode & S_IFMT {
        case S_IFDIR: return .directory
        case S_IFREG: return .regular
        case S_IFLNK: return .link
        default: return .other
        }
    }

    func child(_ name: String) -> SDKDir? {
        guard SDKPaths.isComponent(name) else { return nil }
        let opened = openat(descriptor, name, Self.directoryFlags)
        return opened >= 0 ? SDKDir(descriptor: opened, path: path + "/" + name) : nil
    }

    func childCreating(_ name: String) -> SDKDir? {
        if let existing = child(name) { return existing }
        guard makeDirectory(name) || errno == EEXIST else { return nil }
        return child(name)
    }

    func makeDirectory(_ name: String, mode: mode_t = 0o700) -> Bool {
        SDKPaths.isComponent(name) && mkdirat(descriptor, name, mode) == 0
    }

    func release() { _ = close(descriptor) }

    func identity() -> EntryIdentity? {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { return nil }
        return EntryIdentity(
            device: UInt64(truncatingIfNeeded: status.st_dev), inode: UInt64(truncatingIfNeeded: status.st_ino))
    }

    private func status(of name: String) -> stat? {
        var status = stat()
        return fstatat(descriptor, name, &status, AT_SYMLINK_NOFOLLOW) == 0 ? status : nil
    }

    func kind(of name: String) -> EntryKind {
        var status = stat()
        guard fstatat(descriptor, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT ? .missing : .other
        }
        return Self.kind(status)
    }

    func identity(of name: String) -> EntryIdentity? {
        status(of: name).map {
            EntryIdentity(device: UInt64(truncatingIfNeeded: $0.st_dev), inode: UInt64(truncatingIfNeeded: $0.st_ino))
        }
    }

    /// Device, inode, size and both times of an entry, or `-` when absent: what decides a refresh.
    func stamp(of name: String) -> String {
        guard let info = status(of: name) else { return "-" }
        #if canImport(Darwin)
        let modified = "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
        let changed = "\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
        #else
        let modified = "\(info.st_mtim.tv_sec).\(info.st_mtim.tv_nsec)"
        let changed = "\(info.st_ctim.tv_sec).\(info.st_ctim.tv_nsec)"
        #endif
        let device = UInt64(truncatingIfNeeded: info.st_dev)
        let inode = UInt64(truncatingIfNeeded: info.st_ino)
        return "\(device):\(inode):\(Int64(info.st_size)):\(modified):\(changed)"
    }

    func names() -> [String]? {
        let duplicate = dup(descriptor)
        guard duplicate >= 0 else { return nil }
        guard let stream = fdopendir(duplicate) else {
            _ = close(duplicate)
            return nil
        }
        defer { closedir(stream) }
        // The duplicate shares the descriptor's offset: a second listing must not start where the first one ended.
        rewinddir(stream)
        var names: [String] = []
        while let entry = readdir(stream) {
            // h3-sdk-fix-4-p2 (review 10): a name that is not UTF-8 (possible on Linux) is left out, never decoded to
            // U+FFFD: two such names would become one, and the result would name another entry or none.
            let name = withUnsafePointer(to: &entry.pointee.d_name) { tuple in
                tuple.withMemoryRebound(to: CChar.self, capacity: 256) { raw in
                    HydrangeaPathBytes.string(Array(UnsafeRawBufferPointer(start: UnsafeRawPointer(raw), count: Int(strlen(raw)))))
                }
            }
            guard let name, name != ".", name != ".." else { continue }
            names.append(name)
        }
        return names
    }

    func readFile(_ name: String, limit: Int) -> FileRead {
        guard SDKPaths.isComponent(name) else { return .refused }
        let opened = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard opened >= 0 else { return errno == ENOENT ? .absent : .refused }
        defer { _ = close(opened) }
        var status = stat()
        guard fstat(opened, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG, Int(status.st_size) <= limit else {
            return .refused
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = read(opened, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                return .refused
            }
            if count == 0 { break }
            data.append(buffer, count: count)
            if data.count > limit { return .refused }
        }
        return .data(data)
    }

    /// A new file (`O_CREAT | O_EXCL | O_NOFOLLOW`), written and `fsync`ed; removed again when the write fails.
    func createFile(_ name: String, data: Data, mode: mode_t) -> Bool {
        guard SDKPaths.isComponent(name) else { return false }
        let opened = openat(descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard opened >= 0 else { return false }
        let written = SDKPaths.writeAll(opened, data) && fsync(opened) == 0
        _ = close(opened)
        if !written { _ = unlinkat(descriptor, name, 0) }
        return written
    }

    /// A temporary entry written and `renameat`ed onto `name`.
    func replaceFile(_ name: String, data: Data, mode: mode_t) -> Bool {
        guard SDKPaths.isComponent(name) else { return false }
        let temporary = ".\(name).tmp-\(UUID().uuidString)"
        guard createFile(temporary, data: data, mode: mode) else { return false }
        guard renameat(descriptor, temporary, descriptor, name) == 0 else {
            _ = unlinkat(descriptor, temporary, 0)
            return false
        }
        return true
    }

    func takeLock(_ name: String) -> LockAttempt {
        let lockName = name + ".lock"
        guard SDKPaths.isComponent(lockName) else { return .failed }
        let opened = openat(descriptor, lockName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        if opened >= 0 { return .taken(SDKLock(name: name, descriptor: opened)) }
        return errno == EEXIST ? .held : .failed
    }

    /// Writes the lock's contents (with `original`'s permission bits when given) and `fsync`s it. The lock stays held.
    func fillLock(_ lock: SDKLock, data: Data, modeOf original: String?) -> Bool {
        if let original, let info = status(of: original) {
            _ = fchmod(lock.descriptor, info.st_mode & 0o777)
        }
        return ftruncate(lock.descriptor, 0) == 0 && SDKPaths.writeAll(lock.descriptor, data)
            && fsync(lock.descriptor) == 0
    }

    /// Closes the lock and renames `<name>.lock` onto `<name>` (replacing the entry, never writing through it); on
    /// failure the lock is removed. Consumes the lock either way.
    func commitLock(_ lock: SDKLock) -> Bool {
        _ = close(lock.descriptor)
        guard renameat(descriptor, lock.name + ".lock", descriptor, lock.name) == 0 else {
            _ = unlinkat(descriptor, lock.name + ".lock", 0)
            return false
        }
        return true
    }

    /// Closes and removes the lock.
    func abandonLock(_ lock: SDKLock) {
        _ = close(lock.descriptor)
        _ = unlinkat(descriptor, lock.name + ".lock", 0)
    }

    /// 0, or the `errno` of `renameat`.
    func move(_ name: String, to destination: String) -> Int32 {
        renameat(descriptor, name, descriptor, destination) == 0 ? 0 : errno
    }

    /// Removes `name` and, when it is a directory, everything below it, relative to descriptors; a link is removed as
    /// an entry, never followed. True when nothing is left (an absent entry included).
    func removeTree(_ name: String) -> Bool {
        guard SDKPaths.isComponent(name) else { return false }
        switch kind(of: name) {
        case .missing:
            return true
        case .directory:
            guard let directory = child(name) else { return false }
            for entry in directory.names() ?? [] { _ = directory.removeTree(entry) }
            directory.release()
            return unlinkat(descriptor, name, AT_REMOVEDIR) == 0
        default:
            return unlinkat(descriptor, name, 0) == 0
        }
    }

    /// Removes a non-directory entry.
    func removeEntry(_ name: String) -> Bool {
        SDKPaths.isComponent(name) && unlinkat(descriptor, name, 0) == 0
    }

    func makeLink(_ name: String, target: String) -> Bool {
        SDKPaths.isComponent(name) && symlinkat(target, descriptor, name) == 0
    }

    func linkTarget(_ name: String) -> String? {
        var buffer = [CChar](repeating: 0, count: 4097)
        let count = readlinkat(descriptor, name, &buffer, buffer.count - 1)
        guard count >= 0 else { return nil }
        return String(decoding: buffer[0..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

#else

/// Windows (read, not compiled; H3-D115): the same operations by path through Foundation, today's behaviour and none
/// of the protection.
private struct SDKDir {
    let path: String

    static func at(_ path: String) -> SDKDir? {
        SDKPaths.kind(atPath: path) == .directory ? SDKDir(path: SDKPaths.lexical(path)) : nil
    }

    static func kind(_ attributes: [FileAttributeKey: Any]) -> EntryKind {
        switch attributes[.type] as? FileAttributeType {
        case .typeDirectory?: return .directory
        case .typeRegular?: return .regular
        case .typeSymbolicLink?: return .link
        default: return .other
        }
    }

    static func identity(_ attributes: [FileAttributeKey: Any]) -> EntryIdentity? {
        guard let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value else { return nil }
        let device = (attributes[.deviceIdentifier] as? NSNumber)?.uint64Value ?? 0
        return EntryIdentity(device: device, inode: inode)
    }

    private func full(_ name: String) -> String { (path as NSString).appendingPathComponent(name) }

    func child(_ name: String) -> SDKDir? {
        SDKPaths.isComponent(name) ? SDKDir.at(full(name)) : nil
    }

    func childCreating(_ name: String) -> SDKDir? {
        if let existing = child(name) { return existing }
        _ = makeDirectory(name)
        return child(name)
    }

    func makeDirectory(_ name: String, mode: Int = 0o700) -> Bool {
        SDKPaths.isComponent(name)
            && (try? FileManager.default.createDirectory(atPath: full(name), withIntermediateDirectories: false)) != nil
    }

    func release() {}

    func identity() -> EntryIdentity? { SDKPaths.identity(atPath: path) }
    func kind(of name: String) -> EntryKind { SDKPaths.kind(atPath: full(name)) }
    func identity(of name: String) -> EntryIdentity? { SDKPaths.identity(atPath: full(name)) }

    func stamp(of name: String) -> String {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: full(name)) else { return "-" }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size):\(modified)"
    }

    func names() -> [String]? { try? FileManager.default.contentsOfDirectory(atPath: path) }

    func readFile(_ name: String, limit: Int) -> FileRead {
        switch kind(of: name) {
        case .missing: return .absent
        case .regular:
            guard let data = FileManager.default.contents(atPath: full(name)), data.count <= limit else {
                return .refused
            }
            return .data(data)
        default: return .refused
        }
    }

    func createFile(_ name: String, data: Data, mode: Int) -> Bool {
        SDKPaths.isComponent(name) && kind(of: name) == .missing
            && FileManager.default.createFile(atPath: full(name), contents: data)
    }

    func replaceFile(_ name: String, data: Data, mode: Int) -> Bool {
        SDKPaths.isComponent(name)
            && (try? data.write(to: URL(fileURLWithPath: full(name)), options: .atomic)) != nil
    }

    func takeLock(_ name: String) -> LockAttempt {
        let lockName = name + ".lock"
        if kind(of: lockName) != .missing { return .held }
        return FileManager.default.createFile(atPath: full(lockName), contents: Data())
            ? .taken(SDKLock(name: name)) : .failed
    }

    func fillLock(_ lock: SDKLock, data: Data, modeOf original: String?) -> Bool {
        (try? data.write(to: URL(fileURLWithPath: full(lock.name + ".lock")))) != nil
    }

    func commitLock(_ lock: SDKLock) -> Bool {
        do {
            _ = try FileManager.default.replaceItemAt(
                URL(fileURLWithPath: full(lock.name)), withItemAt: URL(fileURLWithPath: full(lock.name + ".lock")))
            return true
        } catch {
            try? FileManager.default.removeItem(atPath: full(lock.name + ".lock"))
            return false
        }
    }

    func abandonLock(_ lock: SDKLock) { try? FileManager.default.removeItem(atPath: full(lock.name + ".lock")) }

    func move(_ name: String, to destination: String) -> Int32 {
        if kind(of: destination) != .missing { return ENOTEMPTY }
        return (try? FileManager.default.moveItem(atPath: full(name), toPath: full(destination))) != nil ? 0 : EIO
    }

    func removeTree(_ name: String) -> Bool {
        guard SDKPaths.isComponent(name) else { return false }
        if kind(of: name) == .missing { return true }
        return (try? FileManager.default.removeItem(atPath: full(name))) != nil
    }

    func removeEntry(_ name: String) -> Bool { removeTree(name) }

    func makeLink(_ name: String, target: String) -> Bool {
        (try? FileManager.default.createSymbolicLink(atPath: full(name), withDestinationPath: target)) != nil
    }

    func linkTarget(_ name: String) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: full(name))
    }
}

#endif
