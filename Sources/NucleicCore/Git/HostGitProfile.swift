import Foundation
@_spi(HostSafety) import HydrangeaHostSafety
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The key lists of the app-owned profile (section 3.12.2), in the notation of its matcher: `s.n`, `s.*`, `s.X.n` (`X` `*`
/// or a literal, `n` a literal or `*`), `s.**`, `s.X.**`; sections and names lowercased. `carried`, `neverCarried` and
/// `irrelevant` classify every key of `Tests/NucleicCoreTests/Fixtures/git-config-keys.txt`; `userFilesOnly` and
/// `exemptOnly` narrow or widen by source.
enum HostGitProfileKeys {
    static let carried: [String] = [
        // Repository format. Any other `extensions.*` key makes the profile unavailable (R1). git's pages list the
        // extensions only under the heading `extensions.*`, so these entries are named by git's source, not the fixture.
        // Two are carried by value as well as by name (R1's builder and guard; delta review 5, MF2): `refstorage` only as
        // exactly `files` or `reftable` (git 2.56 takes `<format>://<path>` as where to keep every ref), `partialclone`
        // only with a value that does not start with `-` (git passes it to `fetch` as an argument); any other value makes
        // the profile unavailable (`unknownExtension`), never dropped. This matcher compares keys only.
        "core.repositoryformatversion", "extensions.objectformat", "extensions.compatobjectformat",
        "extensions.refstorage", "extensions.partialclone", "extensions.preciousobjects", "extensions.relativeworktrees",
        "extensions.noop",
        // Content conversion. `core.longpaths` is Git for Windows' own key (not in git's pages).
        "core.autocrlf", "core.eol", "core.safecrlf", "core.checkroundtripencoding", "core.filemode", "core.symlinks",
        "core.ignorecase", "core.precomposeunicode", "core.longpaths",
        "core.bigfilethreshold", "core.quotepath", "core.whitespace", "core.commentchar", "core.commentstring",
        "i18n.commitencoding", "i18n.logoutputencoding",
        // Index and stat data. `index.maxpathlen` (new in the 2.56 pages; R6 by 3.12.2's rule): an integer that decides
        // which paths `add` and checkout accept, so dropping it changes what is staged; it names nothing.
        "core.checkstat", "core.trustctime", "core.ignorestat", "core.untrackedcache",
        "core.sparsecheckout", "core.sparsecheckoutcone", "index.version", "index.skiphash", "index.sparse",
        "index.maxpathlen", "feature.manyfiles", "sparse.expectfilesoutsideofpatterns",
        // Storage. The two lock timeouts are capped at `lockTimeoutCapMilliseconds` when carried from the repository.
        "core.compression", "core.loosecompression", "pack.compression", "core.sharedrepository", "core.createobject",
        "core.fsync", "core.fsyncmethod", "core.logallrefupdates", "core.filesreflocktimeout", "core.packedrefstimeout",
        "core.warnambiguousrefs", "core.abbrev",
        // Identity and messages (`init.defaultbranch`: the user's global file, for the no-location calls).
        "user.name", "user.email", "user.useconfigonly", "author.name", "author.email", "committer.name",
        "committer.email", "commit.cleanup", "init.defaultbranch",
        // Branches and remotes. Not in git's pages: `credential.*.username` (git documents `credential.<url>.*`),
        // `submodule.*.path` (a `.gitmodules` key git never reads from config), and git-lfs-config(5)'s `lfs.url`,
        // `lfs.pushurl`, `remote.*.lfsurl`, `remote.*.lfspushurl`. `remote.*.promisor` and `remote.*.partialclonefilter`
        // never for a remote whose name starts with `-` (R1's guard: git passes a promisor's name to `fetch`).
        "branch.*.remote", "branch.*.merge", "branch.*.pushremote", "branch.*.rebase", "branch.autosetupmerge",
        "branch.autosetuprebase", "remote.*.url", "remote.*.pushurl", "remote.*.fetch", "remote.*.push",
        "remote.*.tagopt", "remote.*.prune", "remote.*.prunetags", "remote.*.mirror", "remote.*.promisor",
        "remote.*.partialclonefilter", "remote.*.skipdefaultupdate", "remote.*.lfsurl", "remote.*.lfspushurl",
        "remote.pushdefault", "url.*.insteadof", "url.*.pushinsteadof", "lfs.url", "lfs.pushurl", "push.default",
        "push.autosetupremote", "push.followtags", "pull.rebase", "pull.ff", "fetch.prune", "fetch.prunetags",
        "checkout.defaultremote", "checkout.guess", "credential.username",
        "credential.*.username", "credential.usehttppath", "submodule.*.url", "submodule.*.path", "submodule.*.branch",
        "submodule.*.active",
        // Merging and output (H3-D79: merge.ff, renames, directoryrenames and conflictstyle are carried; rerere no longer
        // is, round 6d: see `neverCarried`).
        "merge.ff", "merge.conflictstyle", "merge.renames", "merge.renamelimit", "merge.directoryrenames", "merge.log",
        "merge.branchdesc", "merge.defaulttoupstream", "merge.suppressdest", "merge.verbosity", "rebase.autosquash",
        "rebase.updaterefs", "rebase.missingcommitscheck",
        "diff.renames", "diff.renamelimit", "diff.algorithm", "diff.noprefix", "diff.mnemonicprefix", "diff.relative",
        "diff.context", "diff.interhunkcontext", "diff.indentheuristic", "diff.suppressblankempty", "status.renames",
        "status.renamelimit", "status.showuntrackedfiles",
        // Network data, from the user's system and global files only (`userFilesOnly`; H3-D94).
        "http.**", "protocol.version", "transfer.fsckobjects", "fetch.fsckobjects", "fetch.fsck.*",
        // Honest-result keys, from every source (H3-D92); `init.defaultobjectformat` and `init.defaultrefformat` from the
        // user's global file into the no-location file.
        "attr.tree", "branch.*.description", "core.usereplacerefs", "transfer.credentialsinurl", "submodule.active",
        "add.ignoreerrors", "merge.renormalize", "core.hidedotfiles", "init.defaultobjectformat",
        "init.defaultrefformat",
    ]

    static let neverCarried: [String] = [
        // Programs, hooks and files git would run or write (3.12.2). `filter.**` and `merge.*.driver` are the
        // repository's; the user's own driver definitions reach `S/global` by R1's separate path (H3-D62).
        // `lfs.extension.**`, `lfs.customtransfer.**` and `lfs.standalonetransferagent` are git-lfs-config(5)'s, not git's.
        "core.fsmonitor", "core.hookspath", "core.editor", "core.pager", "core.askpass", "core.sshcommand",
        "core.gitproxy", "core.alternaterefscommand", "core.worktree", "hook.**", "filter.**", "merge.*.driver",
        "diff.external", "diff.*.textconv", "diff.*.command", "gpg.**", "credential.helper", "credential.*.helper",
        "sequence.editor", "trailer.**", "alias.**", "uploadpack.**", "receive.**", "remote.*.uploadpack",
        "remote.*.receivepack", "remote.*.vcs", "submodule.*.update", "submodule.*.ignore", "lfs.extension.**",
        "lfs.customtransfer.**", "lfs.standalonetransferagent",
        // Strategy names that resolve to `git-merge-<name>` on PATH; `mergeoptions`' `-s` likewise (third review, S3).
        "pull.twohead", "pull.octopus", "branch.*.mergeoptions",
        // Layout and includes the builder decides itself.
        "worktree.userelativepaths", "include.**", "includeif.**", "extensions.worktreeconfig", "core.excludesfile",
        "core.attributesfile",
        // Step 0b (S0-14), programs.
        "gc.recentobjectshook", "interactive.difffilter", "imap.tunnel", "sendemail.smtpserver", "sendemail.cccmd",
        "sendemail.tocmd", "sendemail.headercmd", "pager.*", "browser.*.cmd", "browser.*.path", "web.browser",
        "man.*.cmd", "man.*.path", "man.viewer", "difftool.*.cmd", "difftool.*.path", "mergetool.*.cmd",
        "mergetool.*.path", "guitool.*.cmd", "instaweb.httpd", "instaweb.modulepath", "diff.tool", "diff.guitool",
        "merge.tool", "merge.guitool", "ssh.variant", "core.fsmonitorhookversion",
        // Step 0b, files. `fetch.fsck.skiplist` is also matched by the carried `fetch.fsck.*`: the one named overlap,
        // settled by precedence (never carried).
        "commit.template", "mailmap.file", "mailmap.blob", "blame.ignorerevsfile", "diff.orderfile", "fsck.skiplist",
        "fetch.fsck.skiplist", "init.templatedir", "sendemail.aliasesfile", "sendemail.smtpsslcertpath",
        "fsmonitor.socketdir",
        // Step 0b, transport (H3-D93 for the proxies), and the push signing switch (H3-D93).
        "remote.*.proxy", "remote.*.proxyauthmethod", "protocol.allow", "protocol.*.allow", "fetch.bundleuri",
        "transfer.bundleuri", "promisor.acceptfromserver", "promisor.acceptfromserverurl", "bundle.**", "push.gpgsign",
        // R6: the signing keys and switches of rows d1 and d2 that 3.6.6 carries only for an exempt location, so that
        // `exemptOnly` is a subset of the keys this list matches (`gpg.**` and the credential and ssh keys are above).
        "user.signingkey", "commit.gpgsign", "tag.gpgsign",
        // R6, against the 2.56.1 fixture: keys of `irrelevant` groups that name a program, a file or a directory.
        // `sendemail.*.*` is every per-identity sendemail key (its smtpserver and cmd keys among them) and
        // `sendemail.mailmap.file|blob`; `gitcvs.dbdriver` names the driver module git-cvsserver loads.
        "sendemail.*.*", "format.outputdirectory", "format.signaturefile", "gitcvs.dbname", "gitcvs.dbdriver",
        "gitcvs.logfile", "help.browser", "help.htmlpath", "instaweb.browser",
        // Fourth review, SF1: how git reads the index. A thread count above 1 makes git look for `EOIE` and `IEOT` and
        // load extensions and entry blocks at offsets they name, which the checked index copy's guarantee does not cover
        // (the runner pins `index.threads=1`); the two `record` switches decide whether git writes those blocks. Never
        // from the repository or the user's files, whatever a wider carried pattern may match later.
        "index.threads", "index.recordoffsettable", "index.recordendofindexentries",
        // Round 4b, delta review 2 D6: with it a fetch writes commit-graph files below `objects/info/commit-graphs`, where a
        // planted link sends them outside the repository (the runner pins `fetch.writeCommitGraph=false`).
        "fetch.writecommitgraph",
        // Round 5a, plan 3.14, H3-D66: with it git writes `<GIT_DIR>/sharedindex.<hash>` into the repository's own git
        // directory even for the app's copy of the index, and the copy becomes a split index the guard refuses (the runner
        // pins `core.splitIndex=false`); the two `splitindex.*` tuning keys mean nothing without it.
        "core.splitindex", "splitindex.maxpercentchange", "splitindex.sharedindexexpire",
        // Round 6d (delta review 6, R6-2): rerere writes `preimage`, `postimage` and `thisimage` by name below `rr-cache/`,
        // through a link an agent planted there, and replays a recorded resolution an agent wrote; it runs whenever
        // `rr-cache/` exists unless `rerere.enabled` is false, which the runner pins (a21). Every `rerere.*` key, from
        // every source: with rerere off none of them means anything, and none may turn it back on.
        "rerere.**",
        // Round 6d: `core.protectHFS` and `core.protectNTFS` from no source, so git's own defaults apply (NTFS on since
        // 2.24 everywhere, HFS on on macOS): a repository's `false` would let git check out and stage names such as
        // `.GIT` or `.g\u{200C}it` (an HFS+ ignorable) that the checked index copy refuses anyway. The user's own `false`
        // is not carried either: it buys nothing (the copy refuses those names whatever git is told) and only loosens git.
        "core.protecthfs", "core.protectntfs",
    ]

    /// Carried only from the user's system and global files (`http.**`, `protocol.version`, `transfer.fsckobjects`,
    /// `fetch.fsckobjects`, `fetch.fsck.*`, since round 6f the three push and rewrite keys below, and since round 6g the
    /// two LFS push keys); a subset of the keys `carried` matches.
    static let userFilesOnly: [String] = [
        "http.**", "protocol.version", "transfer.fsckobjects", "fetch.fsckobjects", "fetch.fsck.*",
        // Round 6f (review RC, RC-2 (b); H3-D132): where a push goes. A repository's own `remote.<name>.pushurl` or
        // `url.<base>.insteadOf`/`pushInsteadOf` would send the app's pushes (and its credentials) wherever an agent
        // wrote; the user's own global rules still apply, and an exempt repository's own ones too (`exemptOnly`).
        "remote.*.pushurl", "url.*.insteadof", "url.*.pushinsteadof",
        // Round 6g (review RC, RC6f-6; H3-D145): where git-lfs pushes the objects, by the same rule as `pushurl`. Section
        // and variable match ASCII case-insensitively; the subsection pattern is a wildcard.
        // Round 6h (review Y, Y6g-2; H3-D145 restated): these two keys come from the user's files only (and from the
        // repository when it is exempt), which closes these two keys and not the route. `lfs.url` and
        // `remote.<n>.lfsurl` are still carried from `.git/config`, and git-lfs also reads `lfs.url` and `lfs.pushurl`
        // from the work tree's `.lfsconfig` (integration 6b, fact M10): when the user's files name no LFS push address,
        // those still choose where git-lfs pushes. Moving the two `lfsurl` keys here as well buys nothing while
        // `.lfsconfig` stays, and costs honest repositories that name their LFS server in `.git/config`. The substance is
        // the origin pin of the next landing (1b). The Remotes card says so (M48).
        "lfs.pushurl", "remote.*.lfspushurl",
    ]

    /// Section 3.6.6: carried from the repository only for an exempt location (no agent can write it). Each pattern is
    /// either matched by `neverCarried` (the ssh, credential and signing keys: never carried for any other location) or
    /// by `userFilesOnly` (round 6d's `http.**`: from the user's files only for any other location), so no other location
    /// carries it from the repository.
    static let exemptOnly: [String] = [
        "core.sshcommand", "credential.helper", "credential.*.helper", "gpg.program", "gpg.*.program",
        "gpg.ssh.defaultkeycommand", "gpg.format", "user.signingkey", "commit.gpgsign", "tag.gpgsign",
        // Round 6d (honest-use review H2-6): the repository's own `http.<name>` and `http.<url>.<name>`, every name of
        // git's list (2.56.1 fixture), for an exempt location:
        // - transport data, carried so the exempt repository's fetch and push behave as plain git's: `proxy`,
        //   `proxyauthmethod`, `extraheader` (a bearer header, Azure DevOps), `emptyauth`, `proactiveauth`,
        //   `delegation`, `followredirects`, `version`, `useragent`, `sslverify`, `sslversion`, `sslcipherlist`,
        //   `ssltry`, `sslbackend`, `schannelcheckrevoke`, `schannelusesslcainfo`, `curloptresolve`, `postbuffer`,
        //   `lowspeedlimit`, `lowspeedtime`, `maxrequests`, `minsessions`, `maxretries`, `maxretrytime`, `retryafter`,
        //   `keepaliveidle`, `keepaliveinterval`, `keepalivecount`, `noepsv`, `sslcerttype`, `sslkeytype`,
        //   `sslcertpasswordprotected`, `proxysslcertpasswordprotected`: no file, no program;
        // - files (`sslcainfo`, `sslcapath`, `sslcert`, `sslkey`, `proxysslcainfo`, `proxysslcert`, `proxysslkey`,
        //   `pinnedpubkey`, `cookiefile`): read only, and an exempt repository's config names the user's own files.
        //   For any other location they stay user-files-only, since an agent could plant the file a repository names;
        //   `cookiefile` and `savecookies` remain pinned off (a12; a URL-scoped pair, review row 14, is carried for an
        //   exempt location as plain git reads it);
        // - no `http.*` key names a program.
        "http.**",
        // Round 6e (review A1, S3-9): the per-remote form of the proxy beside `http.proxy`, so an exempt repository's
        // fetch and push use its own proxy as plain git would. Transport data, no program: a proxy URL (git hands it to
        // curl) and an authentication method name. Both stay on `neverCarried` for every other location.
        "remote.*.proxy", "remote.*.proxyauthmethod",
        // Round 6f (RC-2 (b), H3-D132): an exempt repository's own push URL and URL rewrites, as plain git reads them;
        // for every other location they come from the user's files only (`userFilesOnly`).
        "remote.*.pushurl", "url.*.insteadof", "url.*.pushinsteadof",
        // Round 6g (RC6f-6, H3-D145): an exempt repository's own LFS push URLs, as git-lfs reads them there.
        "lfs.pushurl", "remote.*.lfspushurl",
    ]

    /// Documented keys that are neither, by group as 3.12.2 lists them, each with a one-line reason in a comment.
    static let irrelevant: [String] = [
        // Commands the app and the SDK never run.
        "am.**", "apply.**", "blame.**", "browser.**", "clean.requireforce", "column.**", "completion.**",
        "credentialcache.**", "credentialstore.**", "difftool.**", "fastimport.**", "format.**", "gitcvs.**",
        "gitweb.**", "grep.**", "gui.**", "guitool.**", "help.**", "imap.**", "instaweb.**", "interactive.**",
        "lsrefs.**", "mailinfo.**", "man.**", "mergetool.**", "notes.**", "pull.autostash", "remotes.**",
        "replay.**", "revert.**", "sendemail.**", "showbranch.**", "stash.**", "tag.**", "tar.**",
        "uploadarchive.**", "uploadpackfilter.**", "versionsort.**", "web.**", "worktree.guessremote",
        "fsmonitor.**", "fsck.**",
        "rebase.abbreviatecommands", "rebase.backend", "rebase.forkpoint", "rebase.instructionformat",
        "rebase.maxlabellength", "rebase.rebasemerges", "rebase.reschedulefailedexec",
        // Output formats the app does not parse, or pins.
        "advice.**", "color.**", "diff.colormoved", "diff.colormovedws", "diff.dirstat", "diff.statgraphwidth",
        "diff.statnamewidth", "diff.wserrorhighlight", "diff.srcprefix", "diff.dstprefix", "diff.wordregex", "log.**",
        "pretty.**", "status.aheadbehind", "status.branch", "status.comparebranches", "status.displaycommentprefix",
        "status.relativepaths", "status.short", "status.showstash", "merge.stat", "rebase.stat", "commit.status",
        "commit.verbose", "branch.sort", "fetch.output", "fetch.showforcedupdates", "sideband.**", "promisor.quiet",
        "core.notesref", "core.alternaterefsprefixes",
        // Speed or file layout only, with the same objects and refs (automatic gc and maintenance are pinned off).
        "bitmappseudomerge.**", "checkout.workers", "checkout.thresholdforparallelism", "commitgraph.**",
        "core.commitgraph", "core.multipackindex", "core.deltabasecachelimit", "core.packedgitlimit",
        "core.packedgitwindowsize", "core.preloadindex", "core.fsyncobjectfiles", "core.lockfilepid",
        "core.configlocktimeout", "core.prefersymlinkrefs", "core.maxtreedepth", "gc.**", "maintenance.**",
        "pack.allowpackreuse", "pack.deltacachelimit", "pack.deltacachesize", "pack.depth", "pack.indexversion",
        "pack.island", "pack.islandcore", "pack.packsizelimit", "pack.preferbitmaptips", "pack.readreverseindex",
        "pack.threads", "pack.usebitmapboundarytraversal", "pack.usebitmaps", "pack.usepathwalk", "pack.usesparse",
        "pack.window", "pack.windowmemory", "pack.writebitmaphashcache", "pack.writebitmaplookuptable",
        "pack.writereverseindex", "repack.**", "reftable.**", "fetch.negotiationalgorithm", "fetch.parallel",
        "fetch.unpacklimit", "transfer.unpacklimit", "push.usebitmaps", "push.negotiate", "submodule.fetchjobs",
        "diff.autorefreshindex", "feature.experimental",
        // Keys the runner pins or flags (3.6.1, 3.6.2).
        "core.unsetenvvars", "diff.ignoresubmodules", "diff.submodule", "status.submodulesummary", "submodule.recurse",
        "fetch.recursesubmodules", "push.recursesubmodules", "submodule.*.fetchrecursesubmodules",
        "merge.verifysignatures", "diff.trustexitcode", "diff.*.trustexitcode",
        // Driver data that matters only with a driver (the user's own drivers come with theirs, H3-D62).
        "diff.*.binary", "diff.*.cachetextconv", "diff.*.wordregex", "diff.*.xfuncname", "merge.*.name",
        "merge.*.recursive",
        // The server side of other repositories.
        "promisor.advertise", "promisor.checkfields", "promisor.sendfields", "promisor.storefields",
        "transfer.advertiseobjectinfo", "transfer.advertisesid", "transfer.hiderefs",
        // Repository creation with no location.
        "clone.**", "init.defaultsubmodulepathconfig",
        // Branch and remote data the app does not use. `fetch.bundlecreationtoken` (R6): written and read only with a
        // bundle URI, which is never carried.
        "branch.*.deletemerged", "remote.*.advertisedas", "remote.*.followremotehead", "fetch.followremotehead",
        "remote.*.negotiationinclude", "remote.*.negotiationrestrict", "remote.*.serveroption", "push.pushoption",
        "remote.*.skipfetchall", "fetch.all", "push.useforceifincludes", "submodule.alternateerrorstrategy",
        "submodule.alternatelocation", "submodule.propagatebranches", "submodule.*.gitdir", "fetch.bundlecreationtoken",
        // Written by the builder (H3-D95).
        "core.bare",
        // Protected configuration, or read from the system and global files only.
        "safe.**", "trace2.**",
        // R6, against the 2.56.1 fixture. `merge.autostash`: an autostash makes `merge` start a `stash` child, which
        // the runner guards apart (M14); the safe side is to leave it dropped (the app's merges run on a work tree
        // the app stashed or checked first). `rebase.autostash` (fifth review, M1), for the same reason: it makes the app's
        // `rebase` start `stash create` and `stash apply`, whose status runs git inside a populated submodule with that
        // submodule's own filter; the user's own value is not applied to app rebases either (an honest loss).
        // `credential.interactive|protectprotocol|sanitizeprompt`: prompting, which the runner disables and whose
        // helpers it pins (rows c1, c2); the defaults are the strict ones.
        "merge.autostash", "rebase.autostash", "credential.interactive", "credential.protectprotocol",
        "credential.sanitizeprompt",
        // git's own wildcard rows, which name no key: `credential.<url>.*`, `extensions.*`, `feature.*` (each real key
        // is classified by its name above), and `hasconfig:remote.*.url`, an `includeIf` condition git's listing
        // prints (no config entry can have that section name).
        "credential.*.*", "extensions.*", "feature.*", "hasconfig:remote.**",
    ]

    /// The lock timeouts carried from the repository are capped at this many milliseconds.
    static let lockTimeoutCapMilliseconds = 5000

    /// Pure: `key` as `git config --null --list` prints it, against one pattern; a literal subsection compares byte for
    /// byte when `caseInsensitiveSubsection` is false (`carried`) and ASCII case-insensitively when true (`neverCarried`).
    static func matches(_ pattern: String, key: String, caseInsensitiveSubsection: Bool) -> Bool {
        guard let key = ConfigKey(key), let pattern = KeyPattern(pattern) else { return false }
        guard key.section == pattern.section else { return false }
        let subsectionEqual: ([UInt8], [UInt8]) -> Bool = { left, right in
            caseInsensitiveSubsection ? ASCII.lowercased(left) == ASCII.lowercased(right) : left == right
        }
        switch pattern.form {
        case .sectionWide:
            return true
        case .noSubsection(let name):
            return key.subsection == nil && (name == nil || name == key.name)
        case .subsection(let subsection, let name):
            guard let keySubsection = key.subsection else { return false }
            if let subsection, !subsectionEqual(keySubsection, subsection) { return false }
            return name == nil || name == key.name
        case .subsectionWide(let prefix):
            guard let keySubsection = key.subsection else { return false }
            guard let prefix else { return true }
            if subsectionEqual(keySubsection, prefix) { return true }
            guard keySubsection.count > prefix.count, keySubsection[prefix.count] == UInt8(ascii: ".") else {
                return false
            }
            return subsectionEqual(Array(keySubsection[..<prefix.count]), prefix)
        }
    }

    /// A `carried` pattern matches and no `neverCarried` pattern does (`neverCarried` wins; neither: not carried).
    static func isCarried(_ key: String) -> Bool {
        carried.contains { matches($0, key: key, caseInsensitiveSubsection: false) }
            && !neverCarried.contains { matches($0, key: key, caseInsensitiveSubsection: true) }
    }
}

/// Section 3.12.4: a subsection the command renamed, which the replay renames instead of removing.
struct HostGitSectionRename: Sendable, Equatable {
    let from: String   // for example `remote.old`
    let to: String     // `remote.new`
}

/// Section 3.12.4: everything the replay applies to the copy of `<C>/config`, in this order.
struct HostGitReplayPlan: Sendable, Equatable {
    let renames: [HostGitSectionRename]
    let removals: [String]               // whole subsections, only for `remote remove` and `branch -d|-D`
    let changes: [HostGitConfigChange]   // carried keys only

    var isEmpty: Bool {
        renames.isEmpty && removals.isEmpty && changes.isEmpty
    }
}

/// Section 3.12.4: what the runner does before a `commit`.
enum HostGitCommitPrecheck: Sendable, Equatable {
    case none                    // the call already carries `--allow-empty`: run it as it is
    case index                   // `diff --cached --quiet`, then `--allow-empty` when it exits 1
    case paths([String])         // `diff --quiet HEAD -- <paths>` in `runSpliced` batches, then `--allow-empty`
}

/// The app-owned profile's paths and after-steps (sections 3.12.2 and 3.12.4).
enum HostGitProfile {
    /// Flags refused in the profile because git would replace the `shallow` link (section 3.12.2).
    static let shallowWritingFlags: [String] = [
        "--depth", "--deepen", "--shallow-since", "--shallow-exclude", "--unshallow", "--update-shallow",
    ]

    /// Section 3.12.4: the verb or flag the profile refuses in `args` (`branch -m|-M|--move`, `worktree prune`,
    /// `worktree repair`, a shallow-writing flag, `worktree remove` without `--force`, and the `commit` forms that
    /// `commitPrecheck` does not decide); nil when none. The second line (none of these is a form the app issues):
    /// `rm` without `-f`/`--force` (delta review 5, MF3: its local-modification check runs `git status` inside a populated
    /// submodule, under that submodule's own config); `rebase`, `cherry-pick`, `revert` and `am` with `--continue`,
    /// `--skip` or `--edit-todo` (they run agent-written `exec` lines and `git-merge-<strategy>` names from `$GIT_DIR`);
    /// `merge` and `rebase` with a strategy (`-s`, `--strategy`); `submodule` (writes `S/modules`); `sparse-checkout`
    /// (writes `extensions.worktreeConfig` into `S/config`); `bisect run` (review 5, N1).
    static func refusedArgument(in args: [String]) -> String? {
        // Every result is an entry of `RefusedForms`' or `CommitArguments`' fixed tables or of `shallowWritingFlags`,
        // never a byte of `args` (H3-D119).
        guard let verbIndex = Argv.verbIndex(args) else { return nil }
        let rest = Array(args[(verbIndex + 1)...])
        switch args[verbIndex] {
        case "branch":
            if let refused = RefusedForms.branch(rest) { return refused }
        case "worktree":
            if let refused = RefusedForms.worktree(rest) { return refused }
        case "commit":
            // `commit` takes no shallow-writing flag, and its option values (a message) are not scanned for one.
            return CommitArguments(rest).refused
        case "rm":
            if let refused = RefusedForms.rm(rest) { return refused }
        case "rebase", "cherry-pick", "revert", "am":
            if let refused = RefusedForms.sequencerAction(args[verbIndex], rest) { return refused }
            if args[verbIndex] == "rebase", let refused = RefusedForms.strategy("rebase", rest) { return refused }
        case "merge":
            if let refused = RefusedForms.strategy("merge", rest) { return refused }
        case "submodule":
            return RefusedForms.submodule
        case "sparse-checkout":
            return RefusedForms.sparseCheckout
        case "bisect":
            if Argv.positionals(rest).first == "run" { return RefusedForms.bisectRun }
        default:
            break
        }
        return RefusedForms.shallowFlag(rest)
    }

    /// Pure: for a `commit` that `refusedArgument` allows, the pre-check of 3.12.4. `pathspecFilePaths` are the paths
    /// `runPathspecFile` was given (nil for `run`); paths after `--` in `args` count as a pathspec too.
    static func commitPrecheck(_ args: [String], pathspecFilePaths: [String]?) -> HostGitCommitPrecheck {
        guard let verbIndex = Argv.verbIndex(args), args[verbIndex] == "commit" else { return .none }
        let parsed = CommitArguments(Array(args[(verbIndex + 1)...]))
        if parsed.allowEmpty { return .none }
        let paths = (pathspecFilePaths ?? []) + parsed.paths
        if pathspecFilePaths != nil || parsed.pathspecFromFile || !paths.isEmpty { return .paths(paths) }
        return .index
    }

    /// Pure: the first 16 hex digits of SHA-256 of the canonical common directory, the name of its per-repository folder
    /// `P` and the key of its `HostGitRepositoryLock`.
    static func repositoryKey(commonDirectory: String) -> String {
        Digest16.hex(commonDirectory)
    }

    /// Pure: path arithmetic only. `adminDirectoryName == nil` gives `<dataRoot>/host-git/<repositoryKey>/main` (a main
    /// checkout or a bare location); a name gives `…/wt-<16 hex of SHA-256 of the name>`. The name must be one the
    /// `<C>/worktrees` listing gave.
    static func profileDirectory(commonDirectory: String, adminDirectoryName: String?, dataRoot: URL) -> String {
        ProfilePaths.repositoryFolder(commonDirectory: commonDirectory, dataRoot: dataRoot) + "/"
            + ProfilePaths.leaf(adminDirectoryName: adminDirectoryName)
    }

    /// Impure: nil for a main checkout or a bare location; for a linked worktree, the name of the entry of `<C>/worktrees`
    /// (listed through a descriptor opened with the identity step 5a took) whose identity equals `identity.admin`. Throws
    /// `HostGitProfileFailure.buildFailed` when no listed entry has that identity.
    static func listedAdminDirectoryName(location: HostGitLocation, identity: HostGitLocationIdentity) throws -> String? {
        guard location.isLinkedWorktree else { return nil }
        guard let admin = identity.admin else { throw HostGitProfileFailure.buildFailed }
        let worktreesPath = location.commonDirectory + "/worktrees"
        do {
            let common = try HostGitDescriptorFiles.openDirectory(location.commonDirectory, expected: identity.common)
            defer { HostGitDescriptorFiles.close(common) }
            let worktrees = try HostGitDescriptorFiles.openDirectory(named: "worktrees", in: common)
            defer { HostGitDescriptorFiles.close(worktrees) }
            if let expected = identity.commonChildren["worktrees"],
               ProfileFiles.identity(ofDirectory: worktrees, path: worktreesPath) != expected
            {
                throw HostGitProfileFailure.buildFailed
            }
            for name in try ProfileFiles.names(in: worktrees, path: worktreesPath)
            where ProfileFiles.identity(of: name, in: worktrees, path: worktreesPath) == admin {
                return name
            }
        } catch {
            throw HostGitProfileFailure.buildFailed
        }
        throw HostGitProfileFailure.buildFailed
    }

    /// Removes the `S` of `<C>/worktrees/<adminDirectoryName>` (through a descriptor of the per-repository folder, links
    /// removed as entries); nothing when it does not exist. `adminDirectoryName` is a listed name.
    static func removeProfile(commonDirectory: String, adminDirectoryName: String, dataRoot: URL) throws {
        let folder: Int32
        do {
            folder = try HostGitDescriptorFiles.openDirectory(
                ProfilePaths.repositoryFolder(commonDirectory: commonDirectory, dataRoot: dataRoot), expected: nil)
        } catch let failure as SessionFileOpen.Failure where failure.code == ENOENT {
            return
        }
        defer { HostGitDescriptorFiles.close(folder) }
        try HostGitDescriptorFiles.removeTree(
            named: ProfilePaths.leaf(adminDirectoryName: adminDirectoryName), in: folder)
    }

    /// Removes every `wt-<h>` folder of `C`'s per-repository folder whose `h` matches no admin directory's name in
    /// `<C>/worktrees` (listed through a descriptor). Called under the repository's `HostGitRepositoryLock` by every build
    /// and refresh.
    static func sweep(location: HostGitLocation, dataRoot: URL) throws {
        let folderPath = ProfilePaths.repositoryFolder(commonDirectory: location.commonDirectory, dataRoot: dataRoot)
        let folder: Int32
        do {
            folder = try HostGitDescriptorFiles.openDirectory(folderPath, expected: nil)
        } catch let failure as SessionFileOpen.Failure where failure.code == ENOENT {
            return
        }
        defer { HostGitDescriptorFiles.close(folder) }

        let common = try HostGitDescriptorFiles.openDirectory(location.commonDirectory, expected: nil)
        defer { HostGitDescriptorFiles.close(common) }
        var live = Set<String>()
        let worktrees: Int32?
        do {
            worktrees = try HostGitDescriptorFiles.openDirectory(named: "worktrees", in: common)
        } catch let failure as SessionFileOpen.Failure where failure.code == ENOENT {
            worktrees = nil   // no `<C>/worktrees`: no linked worktree exists, so every `wt-<h>` is stale
        }
        if let worktrees {
            defer { HostGitDescriptorFiles.close(worktrees) }
            for name in try ProfileFiles.names(in: worktrees, path: location.commonDirectory + "/worktrees") {
                live.insert(ProfilePaths.leaf(adminDirectoryName: name))
            }
        }
        for entry in try ProfileFiles.names(in: folder, path: folderPath)
        where ProfilePaths.isWorktreeLeaf(entry) && !live.contains(entry) {
            try HostGitDescriptorFiles.removeTree(named: entry, in: folder)
        }
    }

    /// Pure: the config replay (3.12.4). Carried keys whose value lists differ between the two listings of `S/config`.
    static func replayChanges(before: [HostGitKeyValue], after: [HostGitKeyValue]) -> [HostGitConfigChange] {
        let old = KeyedValues(before.filter { HostGitProfileKeys.isCarried($0.key) })
        let new = KeyedValues(after.filter { HostGitProfileKeys.isCarried($0.key) })
        var changes: [HostGitConfigChange] = []
        for key in new.order + old.order.filter({ !new.contains($0) }) {
            let newValues = new.values(of: key)
            guard !KeyedValues.sameValues(old.values(of: key), newValues) else { continue }
            changes.append(HostGitConfigChange(
                key: new.spelling(of: key) ?? old.spelling(of: key) ?? "", values: newValues))
        }
        return changes
    }

    /// Pure: the plan for one call, with `remote rename X Y` (and `branch -m|-M X Y`) as a rename and
    /// `remote remove`/`branch -d|-D` as the only removals; `verb` and `arguments` are the call's.
    static func replayPlan(before: [HostGitKeyValue], after: [HostGitKeyValue], verb: String, arguments: [String])
        -> HostGitReplayPlan
    {
        var renames: [HostGitSectionRename] = []
        var removals: [String] = []
        let positional = Argv.positionals(arguments)
        // "Subsection X vanished and Y appeared" (3.12.4), in the two listings of `S/config`.
        let renamed: (String, String, String) -> Bool = { section, from, to in
            ReplaySections.has(before, section: section, subsection: from)
                && !ReplaySections.has(after, section: section, subsection: from)
                && ReplaySections.has(after, section: section, subsection: to)
                && !ReplaySections.has(before, section: section, subsection: to)
        }
        let vanished: (String, String) -> Bool = { section, name in
            ReplaySections.has(before, section: section, subsection: name)
                && !ReplaySections.has(after, section: section, subsection: name)
        }
        switch verb {
        case "remote":
            if positional.count >= 3, positional[0] == "rename", renamed("remote", positional[1], positional[2]) {
                renames.append(HostGitSectionRename(from: "remote." + positional[1], to: "remote." + positional[2]))
            } else if positional.count >= 2, positional[0] == "remove" || positional[0] == "rm",
                      vanished("remote", positional[1])
            {
                removals.append("remote." + positional[1])
            }
        case "branch":
            let mode = Argv.branchMode(arguments)
            if mode.moves {
                if positional.count >= 2, renamed("branch", positional[0], positional[1]) {
                    renames.append(HostGitSectionRename(from: "branch." + positional[0], to: "branch." + positional[1]))
                }
            } else if mode.deletes {
                for name in positional where vanished("branch", name) && !removals.contains("branch." + name) {
                    removals.append("branch." + name)
                }
            }
        default:
            break
        }
        let moved = ReplaySections.applying(renames: renames, removals: removals, to: before)
        return HostGitReplayPlan(renames: renames, removals: removals, changes: replayChanges(before: moved, after: after))
    }

    /// Pure: the `git config --file <configFile> …` argument lists that apply `plan` (renames first).
    /// A change whose new values hold a valueless entry has no argument list here (`git config` cannot write one,
    /// H3-D88): `applyReplay` appends to the values the copy already holds, or gives up.
    static func replayArguments(_ plan: HostGitReplayPlan, configFile: String) -> [[String]] {
        ReplaySteps.arguments(plan, configFile: configFile, current: nil) ?? []
    }

    /// Section 3.12.4: applies `plan` to a copy of `<C>/config` and installs it under `config.lock` through a descriptor of
    /// C whose identity equals `identity.common`. `probe(args, cwd)` runs `git config --file <copy> …` with no location.
    /// Returns false when it gave up (LOG18 `replay=lost`); throws only for the copy's I/O. Applies the plan as it is: the
    /// runner and the launch step use `applyReplay(_:before:location:identity:dataRoot:probe:)`.
    static func applyReplay(
        _ plan: HostGitReplayPlan, location: HostGitLocation, identity: HostGitLocationIdentity, dataRoot: URL,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async throws -> Bool {
        if plan.isEmpty { return true }
        return try await installReplay(
            plan, before: nil, location: location, identity: identity, dataRoot: dataRoot, probe: probe).installed
    }

    /// Section 3.12.4 as the runner and the launch step apply a journaled call's plan (a new overload, delta review 5, N2;
    /// fix round 3 of part D): `applyReplay`'s steps, with two narrowings of `plan.changes`.
    /// - Before the lock (pure): only keys carried FROM a repository (review 5, N7): carried, not a user-files-only key
    ///   (`http.**`, `protocol.version`, `transfer.fsckobjects`, `fetch.fsckobjects`, `fetch.fsck.*`), not `init.*`, not
    ///   `core.bare`. The builder puts no other key into `S/config` on the repository's behalf.
    /// - Under `config.lock`, against the listing of the copy of `<C>/config` read under that lock (review 5, S3(c), moved
    ///   under the lock): per changed key, applied only where `<C>/config` still holds the values `before` (the journal's
    ///   before-listing of `S/config`) holds for it; dropped as already present where it holds the new values; dropped as
    ///   contradicted otherwise (a later change of someone else's is never reverted). Keys of a section the plan renames
    ///   or removes are kept as planned.
    /// Returns whether it installed (false: it gave up, LOG18 `lost`), the number of changes applied, and the two counts of
    /// dropped changes. Nothing left to apply is `installed` with nothing written (the lock abandoned).
    ///
    /// Round 6h (review Y, Y6g-1; H3-D167): `firstURLOnly` is the builder's own condition for carrying only the first
    /// `remote.<n>.url` of each remote (`!keepsRepositoryPrograms`; the runner passes it from the call's after-record).
    /// When true, the three-way rule compares against `<C>/config`'s listing REDUCED by that rule
    /// (`ReplayNarrowing.firstRemoteURLs`), which is what `S/config` was rendered from: a URL change made in the app on a
    /// remote with two or more `url` values is then found where `before` left it and is applied. The write itself still
    /// sees the unreduced listing, so its `--replace-all` replaces every value of the key: the extra values leave
    /// `<C>/config` and are never re-added. A change that still cannot be applied (contradicted, or the lock not taken)
    /// is `installed == false` or counted contradicted, and the runner reports a `remote` or `config` call's loss
    /// (`HostGitRefusal.settingsChangeNotSaved`, M51). False (the default, and the launch completion): the listing as it
    /// is, as before round 6h.
    static func applyReplay(
        _ plan: HostGitReplayPlan, before: [HostGitKeyValue], location: HostGitLocation,
        identity: HostGitLocationIdentity, dataRoot: URL, firstURLOnly: Bool = false,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async throws -> (installed: Bool, applied: Int, alreadyPresent: Int, contradicted: Int) {
        let carried = ReplayNarrowing.carriedFromRepository(plan)
        if carried.isEmpty { return (true, 0, 0, 0) }
        return try await installReplay(
            carried, before: before, location: location, identity: identity, dataRoot: dataRoot,
            firstURLOnly: firstURLOnly, probe: probe)
    }

    /// The steps of both `applyReplay`s; `before` nil applies `plan` as it is. `firstURLOnly` (with `before` only): the
    /// three-way rule's listing reduced by the builder's first-URL rule (round 6h, Y6g-1).
    private static func installReplay(
        _ plan: HostGitReplayPlan, before: [HostGitKeyValue]?, location: HostGitLocation,
        identity: HostGitLocationIdentity, dataRoot: URL, firstURLOnly: Bool = false,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async throws -> (installed: Bool, applied: Int, alreadyPresent: Int, contradicted: Int) {
        let gaveUp = (installed: false, applied: 0, alreadyPresent: 0, contradicted: 0)
        // Step 1: C by descriptor, with the location's identity.
        let common: Int32
        do {
            common = try HostGitDescriptorFiles.openDirectory(location.commonDirectory, expected: identity.common)
        } catch {
            return gaveUp
        }
        defer { HostGitDescriptorFiles.close(common) }
        // Step 2: git's own lock, retried every 50 ms for up to two seconds.
        guard let lockDescriptor = await ReplaySteps.takeConfigLock(in: common) else { return gaveUp }
        var committed = false
        defer {
            if !committed {
                HostGitDescriptorFiles.abandonLock(named: "config", in: common, lockDescriptor: lockDescriptor)
            }
        }
        // Step 3: `config` relative to the descriptor; a link or anything but a regular file gives up. A missing one is
        // empty, as git's writer would create it.
        let original: Data
        do {
            original = try HostGitDescriptorFiles.readRegularFile(
                named: "config", in: common, limit: ReplaySteps.configReadLimit)
        } catch let failure as SessionFileOpen.Failure where failure.code == ENOENT {
            original = Data()
        } catch {
            return gaveUp
        }
        // Step 4: the change applied to an app-owned copy, with no location and the empty working directory.
        let copyFolder = ProfilePaths.hostGitFolder(dataRoot: dataRoot) + "/replay"
        try FileManager.default.createDirectory(
            atPath: copyFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let copyPath = copyFolder + "/" + UUID().uuidString
        _ = try SessionFileOpen.writeNewFile(copyPath, contents: original, mode: 0o600)
        defer { try? SessionFileOpen.removeEntry(copyPath) }
        guard let cwd = try? HostGitExecutables.emptyWorkingDirectory() else { return gaveUp }
        let current: [HostGitKeyValue]
        do {
            current = ConfigListing.parse(
                Array(try await probe(["config", "--file", copyPath, "--null", "--list"], cwd).utf8))
        } catch {
            return gaveUp
        }
        // The three-way rule, on what the lock protects: `current` is `<C>/config` as it is under the lock. Round 6h
        // (Y6g-1): for a non-exempt profile, compared as the builder rendered it (only the first `remote.<n>.url` of each
        // remote); `ReplaySteps.arguments` below still gets the whole listing.
        var effective = plan
        var alreadyPresent = 0
        var contradicted = 0
        if let before {
            let compared = firstURLOnly ? ReplayNarrowing.firstRemoteURLs(current) : current
            let narrowed = ReplayNarrowing.threeWay(plan, before: before, current: compared)
            effective = narrowed.plan
            alreadyPresent = narrowed.alreadyPresent
            contradicted = narrowed.contradicted
            if effective.isEmpty { return (true, 0, alreadyPresent, contradicted) }
        }
        guard let steps = ReplaySteps.arguments(effective, configFile: copyPath, current: current) else {
            return (false, 0, alreadyPresent, contradicted)
        }
        for arguments in steps {
            do {
                _ = try await probe(arguments, cwd)
            } catch {
                return (false, 0, alreadyPresent, contradicted)
            }
        }
        // Step 5: the copy's bytes into the held lock, renamed onto `config` relative to the descriptor.
        let edited = try SessionFileOpen.readRegularFile(copyPath, limit: ReplaySteps.copyReadLimit)
        do {
            try HostGitDescriptorFiles.commitLock(
                named: "config", in: common, lockDescriptor: lockDescriptor, contents: edited)
        } catch {
            return (false, 0, alreadyPresent, contradicted)
        }
        committed = true
        return (true, effective.changes.count, alreadyPresent, contradicted)
    }

    /// Pure: the bytes a `.git` file must hold when `content` names `<profileCommonDirectory>/worktrees/<n>`; else nil.
    static func fixedPointer(_ content: [UInt8], profileCommonDirectory: String, commonDirectory: String) -> [UInt8]? {
        guard let target = PointerText.target(content),
              let name = PointerText.adminName(target, under: profileCommonDirectory),
              let common = PointerText.lexical(commonDirectory)
        else { return nil }
        return Array("gitdir: \(common)/worktrees/\(name)\n".utf8)
    }

    /// Section 3.12.4: the fix-up of the one path the app passed to `worktree add` or `worktree move`, by descriptor writes
    /// after the link-free walk, with the `config.worktree` copy into its admin directory (the calling git directory's
    /// file, without `core.bare` entries that are `true` and without any `core.worktree`). True when `.git` was rewritten.
    static func fixUpWorktree(
        location: HostGitLocation, profile: HostGitReadLocation, path: String, trust: HostGitTrustSnapshot
    ) throws -> Bool {
        guard let walked = HostGitLocationResolver.linkFreePath(path, trust: trust) else {
            throw HostGitLocationRefusal.pointerMismatch
        }
        guard let walkedIdentity = HostGitLocationIdentity.workTreeIdentity(walked) else {
            throw SessionFileOpen.Failure(code: ENOENT)
        }
        let tree = try HostGitDescriptorFiles.openDirectory(walked, expected: walkedIdentity)
        defer { HostGitDescriptorFiles.close(tree) }
        let content = [UInt8](try HostGitDescriptorFiles.readRegularFile(
            named: ".git", in: tree, limit: HostGitLocationResolver.pointerReadLimit))
        var rewritten = false
        if let fixed = fixedPointer(
            content, profileCommonDirectory: profile.commonDirectory, commonDirectory: location.commonDirectory)
        {
            try HostGitDescriptorFiles.replaceFile(named: ".git", in: tree, contents: Data(fixed))
            rewritten = true
        }
        // The `config.worktree` copy is data only: a failure leaves the new worktree without the copied keys (as
        // H3-D105 accepts at launch) and neither undoes nor hides the pointer's rewrite.
        if let target = PointerText.target(content),
           let name = PointerText.adminName(target, under: profile.commonDirectory)
            ?? PointerText.adminName(target, under: location.commonDirectory)
        {
            try? WorktreeConfigCopy.copy(location: location, adminName: name, backLink: walked + "/.git")
        }
        return rewritten
    }

    /// The launch half of 3.12.4. As `fixUpWorktree`, for a `.git` at `path` naming `<P>/<s>/worktrees/<n>`, where `P` is
    /// `location.commonDirectory`'s per-repository folder under `dataRoot` and `<s>` any one component; rewrites it to
    /// `<C>/worktrees/<n>` by the same descriptor method, after the same link-free walk. No `config.worktree` copy. True
    /// when `.git` was rewritten.
    static func fixUpWorktreeAtLaunch(
        location: HostGitLocation, path: String, dataRoot: URL, trust: HostGitTrustSnapshot
    ) throws -> Bool {
        guard let walked = HostGitLocationResolver.linkFreePath(path, trust: trust) else {
            // The walk answers nil for a link (or a non-directory) below an agent-writable root, and also for a component
            // that is MISSING there (fix round 6c, G10). Missing is a worktree that is gone: nothing to fix. Told apart by
            // the deepest ancestor the walk accepts and one `lstat` of the component after it: absent (ENOENT) answers
            // false; anything there (a link, a file, a FIFO, an error) stays the refusal. Nothing is written either way.
            #if !os(Windows)
            // Cut at bytes (round 6d, item 12: `HostPathBytes.lexicalComponents`); a path it refuses stays the refusal.
            let absolute = path.utf8.first == HostPathBytes.slash
                ? path : FileManager.default.currentDirectoryPath + "/" + path
            guard let parts = HostPathBytes.lexicalComponents(absolute) else {
                throw HostGitLocationRefusal.pointerMismatch
            }
            var count = parts.count - 1
            while count >= 0 {
                if let base = HostGitLocationResolver.linkFreePath(
                       "/" + parts[..<count].joined(separator: "/"), trust: trust)
                {
                    var info = stat()
                    if lstat((base == "/" ? "" : base) + "/" + parts[count], &info) != 0, errno == ENOENT {
                        return false
                    }
                    break
                }
                count -= 1
            }
            #endif
            throw HostGitLocationRefusal.pointerMismatch
        }
        // A recorded worktree that no longer exists has nothing to fix.
        guard let walkedIdentity = HostGitLocationIdentity.workTreeIdentity(walked) else { return false }
        let tree = try HostGitDescriptorFiles.openDirectory(walked, expected: walkedIdentity)
        defer { HostGitDescriptorFiles.close(tree) }
        let content: [UInt8]
        do {
            content = [UInt8](try HostGitDescriptorFiles.readRegularFile(
                named: ".git", in: tree, limit: HostGitLocationResolver.pointerReadLimit))
        } catch let failure as SessionFileOpen.Failure where failure.code == ENOENT {
            return false
        }
        let folder = ProfilePaths.repositoryFolder(commonDirectory: location.commonDirectory, dataRoot: dataRoot)
        guard let target = PointerText.target(content),
              let profileName = PointerText.profileName(target, under: folder),
              let fixed = fixedPointer(
                  content, profileCommonDirectory: folder + "/" + profileName,
                  commonDirectory: location.commonDirectory)
        else { return false }
        try HostGitDescriptorFiles.replaceFile(named: ".git", in: tree, contents: Data(fixed))
        return true
    }
}

/// Section 3.12.4: pending replays across a crash, under `<dataRoot>/host-git/journal`. An entry also records the `S` the
/// call ran in, since there is one per git directory.
enum HostGitReplayJournal {
    /// Records a pending replay before the spawn.
    static func record(
        _ before: [HostGitKeyValue], verb: String, arguments: [String], commonDirectory: String,
        profileDirectory: String, dataRoot: URL
    ) throws {
        let entry = JournalEntry(
            commonDirectory: commonDirectory, verb: verb, arguments: arguments, profileDirectory: profileDirectory,
            before: before.map { JournalValue(key: $0.key, value: $0.value) })
        let data = try JSONEncoder().encode(entry)
        let folderPath = JournalFiles.folder(dataRoot: dataRoot)
        try FileManager.default.createDirectory(
            atPath: folderPath, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let folder = try HostGitDescriptorFiles.openDirectory(folderPath, expected: nil)
        defer { HostGitDescriptorFiles.close(folder) }
        // A new entry gets mode 0600 (`replaceFile`'s mode for a new name): it may hold remote URLs.
        try HostGitDescriptorFiles.replaceFile(
            named: HostGitProfile.repositoryKey(commonDirectory: commonDirectory), in: folder, contents: data)
    }

    /// The recorded before-listing, verb, arguments and `S`; nil when nothing is pending.
    static func pending(commonDirectory: String, dataRoot: URL)
        -> (before: [HostGitKeyValue], verb: String, arguments: [String], profileDirectory: String)?
    {
        guard let folder = try? HostGitDescriptorFiles.openDirectory(
                  JournalFiles.folder(dataRoot: dataRoot), expected: nil)
        else { return nil }
        defer { HostGitDescriptorFiles.close(folder) }
        guard let data = try? HostGitDescriptorFiles.readRegularFile(
                  named: HostGitProfile.repositoryKey(commonDirectory: commonDirectory), in: folder,
                  limit: JournalFiles.readLimit),
              let entry = try? JSONDecoder().decode(JournalEntry.self, from: data),
              Array(entry.commonDirectory.utf8) == Array(commonDirectory.utf8)
        else { return nil }
        return (
            before: entry.before.map { HostGitKeyValue(key: $0.key, value: $0.value) }, verb: entry.verb,
            arguments: entry.arguments, profileDirectory: entry.profileDirectory)
    }

    /// Removes `commonDirectory`'s pending entry.
    static func clear(commonDirectory: String, dataRoot: URL) {
        guard let folder = try? HostGitDescriptorFiles.openDirectory(
                  JournalFiles.folder(dataRoot: dataRoot), expected: nil)
        else { return }
        defer { HostGitDescriptorFiles.close(folder) }
        try? HostGitDescriptorFiles.removeTree(
            named: HostGitProfile.repositoryKey(commonDirectory: commonDirectory), in: folder)
    }
}

/// The launch step of 3.12.4 and the completion of a pending replay, in one place.
enum HostGitLaunchRecovery {
    /// Round 6h: the `S` is the one the app computes for the repository and that the entry recorded; an entry naming any
    /// other folder replays nothing (`LaunchSteps.recomputedProfileDirectory`, `lost`, one log line without paths).
    /// Completes `location.commonDirectory`'s pending journal entry, if any: lists the recorded `S/config` (`probe` runs
    /// `git config --file <S>/config --null --list` with no location), plans the replay against the recorded
    /// before-listing (`HostGitProfile.replayPlan`) and installs it with `HostGitProfile.applyReplay(_:before:…)` under
    /// `identity` (keys carried from a repository only, three-way against the recorded before-listing under `config.lock`,
    /// as the runner's replay); the entry is cleared whatever the outcome. The caller holds the repository's `HostGitRepositoryLock`, so every `probe`
    /// call here (and in `applyReplay`) runs with `cwd` = `HostGitExecutables.emptyWorkingDirectory()`. Returns LOG18's
    /// `replay=` value (`ok`, `lost` or `none`).
    static func completePendingReplay(
        location: HostGitLocation, identity: HostGitLocationIdentity, dataRoot: URL,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async -> String {
        await LaunchSteps.completePendingReplay(
            location: location, identity: identity, dataRoot: dataRoot, probe: probe).replay
    }

    /// The one launch call, from `recoverInterruptedGitOperations` after `HostGitTrust.merge`. For each distinct project
    /// root of `worktrees`, and for every other recorded common directory of `trust`, under that repository's lock:
    /// resolves the main checkout's location (`HostGitLocationResolver.checkWorkTree`; a refusal skips that repository and
    /// is logged as LOG2), `completePendingReplay`, then `HostGitProfile.fixUpWorktreeAtLaunch` for each of that root's
    /// worktree paths. Then `HostGitReadRepository.sweepUnrecordedRepositories` once (the app's own folders only). Never
    /// throws; logs LOG18 per repository.
    static func run(
        worktrees: [(projectRoot: String, worktreePath: String)], trust: HostGitTrustSnapshot, dataRoot: URL,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async {
        var roots: [String] = []
        var pathsByRoot: [String: [String]] = [:]
        for item in worktrees {
            if pathsByRoot[item.projectRoot] == nil {
                roots.append(item.projectRoot)
                pathsByRoot[item.projectRoot] = []
            }
            pathsByRoot[item.projectRoot]?.append(item.worktreePath)
        }
        var handled = Set<String>()
        for root in roots {
            if let common = await LaunchSteps.recover(
                workTree: root, worktreePaths: pathsByRoot[root] ?? [], skipping: handled, trust: trust,
                dataRoot: dataRoot, probe: probe)
            {
                handled.insert(common)
            }
        }
        for common in trust.recordedCommonDirectories.sorted() where !handled.contains(common) {
            guard let workTree = LaunchSteps.workTree(ofCommonDirectory: common) else { continue }
            if let resolved = await LaunchSteps.recover(
                workTree: workTree, worktreePaths: [], skipping: handled, trust: trust, dataRoot: dataRoot,
                probe: probe)
            {
                handled.insert(resolved)
            }
        }
        // The sweep writes its own LOG13 `event=swept` line (part R1; the supervisor's ruling).
        _ = await HostGitReadRepository.sweepUnrecordedRepositories(dataRoot: dataRoot)
    }
}

// MARK: - Private: the matcher

/// ASCII-only case folding (git folds section and variable names this way; subsections are bytes).
private enum ASCII {
    static func lowercased(_ bytes: [UInt8]) -> [UInt8] {
        bytes.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }
    }
}

/// A key as `git config --null --list` prints it: the section before the first dot, the name after the last, and the
/// subsection (possibly empty, possibly dotted) between them. Sections and names are folded; the subsection is bytes.
private struct ConfigKey {
    let section: [UInt8]
    let subsection: [UInt8]?
    let name: [UInt8]

    init?(_ key: String) {
        let bytes = Array(key.utf8)
        let dot = UInt8(ascii: ".")
        guard let first = bytes.firstIndex(of: dot), let last = bytes.lastIndex(of: dot) else { return nil }
        section = ASCII.lowercased(Array(bytes[..<first]))
        name = ASCII.lowercased(Array(bytes[(last + 1)...]))
        subsection = first == last ? nil : Array(bytes[(first + 1)..<last])
    }
}

/// One of the five pattern forms of 3.12.2.
private struct KeyPattern {
    enum Form {
        case sectionWide                                   // `s.**`
        case noSubsection(name: [UInt8]?)                  // `s.n`, `s.*` (nil: any name)
        case subsection([UInt8]?, name: [UInt8]?)          // `s.X.n` (nil: `*`)
        case subsectionWide([UInt8]?)                      // `s.X.**`
    }

    let section: [UInt8]
    let form: Form

    init?(_ pattern: String) {
        let bytes = Array(pattern.utf8)
        let dot = UInt8(ascii: ".")
        guard let first = bytes.firstIndex(of: dot) else { return nil }
        section = ASCII.lowercased(Array(bytes[..<first]))
        let rest = Array(bytes[(first + 1)...])
        let star: [UInt8] = [UInt8(ascii: "*")]
        let stars: [UInt8] = star + star
        if rest == stars {
            form = .sectionWide
        } else if let last = rest.lastIndex(of: dot) {
            let subsection = Array(rest[..<last])
            let name = Array(rest[(last + 1)...])
            let literalSubsection: [UInt8]? = subsection == star ? nil : subsection
            if name == stars {
                form = .subsectionWide(literalSubsection)
            } else {
                form = .subsection(literalSubsection, name: name == star ? nil : ASCII.lowercased(name))
            }
        } else {
            form = .noSubsection(name: rest == star ? nil : ASCII.lowercased(rest))
        }
    }
}

// MARK: - Private: hashing and paths

private enum Digest16 {
    /// The first 16 hex digits of SHA-256 of the UTF-8 bytes of `text` (`HostGitNotices.repositoryHash` keeps 8).
    static func hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { byte in
            let digits = String(byte, radix: 16)
            return byte < 0x10 ? "0" + digits : digits
        }.joined()
    }
}

private enum ProfilePaths {
    /// `<dataRoot>/host-git`, by string arithmetic (no file-system access).
    static func hostGitFolder(dataRoot: URL) -> String {
        var root = dataRoot.path
        while root.count > 1 && root.hasSuffix("/") { root.removeLast() }
        return (root == "/" ? "" : root) + "/host-git"
    }

    /// `P` = `<dataRoot>/host-git/<repositoryKey>`.
    static func repositoryFolder(commonDirectory: String, dataRoot: URL) -> String {
        hostGitFolder(dataRoot: dataRoot) + "/" + HostGitProfile.repositoryKey(commonDirectory: commonDirectory)
    }

    /// `main`, or `wt-<16 hex of SHA-256 of the listed name>`.
    static func leaf(adminDirectoryName: String?) -> String {
        guard let adminDirectoryName else { return "main" }
        return "wt-" + Digest16.hex(adminDirectoryName)
    }

    /// `wt-` and 16 lowercase hex digits: the only entries `sweep` removes.
    static func isWorktreeLeaf(_ name: String) -> Bool {
        guard name.hasPrefix("wt-") else { return false }
        let digits = name.utf8.dropFirst(3)
        return digits.count == 16 && digits.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }
}

/// Listings and identities relative to a descriptor (by path on Windows, where the descriptor is a handle).
private enum ProfileFiles {
    static func names(in directory: Int32, path: String) throws -> [String] {
        #if os(Windows)
        return try FileManager.default.contentsOfDirectory(atPath: path)
        #else
        let copy = dup(directory)
        guard copy >= 0 else { throw SessionFileOpen.Failure(code: errno) }
        guard let stream = fdopendir(copy) else {
            let code = errno
            HostGitDescriptorFiles.close(copy)
            throw SessionFileOpen.Failure(code: code)
        }
        // `closedir` closes the duplicate; the caller's descriptor stays open and is rewound first.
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
            // A name that is not UTF-8 cannot be any caller's; it is left out.
            if let name = String(bytes: bytes, encoding: .utf8) { names.append(name) }
        }
        return names
        #endif
    }

    static func identity(of name: String, in directory: Int32, path: String) -> SessionFileOpen.Identity? {
        #if os(Windows)
        return HostGitLocationIdentity.workTreeIdentity(path + "/" + name)
        #else
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        return SessionFileOpen.Identity(info)
        #endif
    }

    static func identity(ofDirectory directory: Int32, path: String) -> SessionFileOpen.Identity? {
        #if os(Windows)
        return HostGitLocationIdentity.workTreeIdentity(path)
        #else
        return SessionFileOpen.identity(ofDescriptor: directory)
        #endif
    }
}

// MARK: - Private: argument parsing

private enum Argv {
    /// Global options whose value is the next argument (as `GitCredentialPolicy.subcommand(of:)` reads them).
    static let globalValueOptions: Set<String> = [
        "-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--super-prefix", "--config-env",
    ]

    static func verbIndex(_ args: [String]) -> Int? {
        var index = 0
        while index < args.count {
            let argument = args[index]
            guard argument.hasPrefix("-") else { return index }
            index += globalValueOptions.contains(argument) ? 2 : 1
        }
        return nil
    }

    /// The arguments that are not options; every argument after `--`.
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

    /// `branch`'s mode: a rename (`-m`, `-M`, `--move`) or a delete (`-d`, `-D`, `--delete`).
    static func branchMode(_ arguments: [String]) -> (moves: Bool, deletes: Bool) {
        var moves = false
        var deletes = false
        for argument in arguments {
            if argument == "--" { break }
            if argument.hasPrefix("--") {
                let name = String(argument.prefix { $0 != "=" })
                if name.count >= 4, "--move".hasPrefix(name) { moves = true }
                if name.count >= 4, "--delete".hasPrefix(name) { deletes = true }
            } else if argument.hasPrefix("-"), argument.count > 1 {
                for flag in argument.dropFirst() {
                    if flag == "u" { break }   // `-u<upstream>`: the rest is a value
                    if flag == "m" || flag == "M" { moves = true }
                    if flag == "d" || flag == "D" { deletes = true }
                }
            }
        }
        return (moves, deletes)
    }
}

/// The refused forms of 3.12.4 (a fixed table; H3-D119: a result never holds a caller's byte).
private enum RefusedForms {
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

    /// `rm` without `-f` or `--force` (or a prefix of it git accepts) before `--`: git's local-modification check
    /// (`check_local_mod`) starts `git status --ignore-submodules=none` inside every populated submodule on the path list;
    /// `-f` skips the check (delta review 5, MF3).
    static func rm(_ rest: [String]) -> String? {
        for argument in rest {
            if argument == "--" { break }
            if argument.hasPrefix("--") {
                let name = String(argument.prefix { $0 != "=" })
                if name.count >= 3, "--force".hasPrefix(name) { return nil }
            } else if argument.hasPrefix("-"), argument.count > 1, argument.dropFirst().contains("f") {
                return nil   // `rm`'s short options (`-f`, `-n`, `-q`, `-r`) take no value: `-rf` is `-r -f`
            }
        }
        return rmWithoutForce
    }

    /// `<verb> --continue|--skip|--edit-todo` before `--`, as a fixed entry. Review 1, SF4: git's option parser also takes
    /// a unique prefix (`--cont`, `--sk`, `--edit-t`), so any prefix of an action is refused too (an ambiguous one, such as
    /// `--s`, git refuses anyway), except `--edit`, which `cherry-pick` and `revert` take exactly as their own option.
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

    /// `merge` or `rebase` with a strategy: `-s <name>`, `-s<name>` (alone or ending a cluster), `--strategy[=]<name>` or
    /// a prefix of it git could take (an ambiguous one is refused too). The values of the options that take one are
    /// skipped, so a message is never read as an option.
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
                    if letter == "S" { break }   // `-S<keyid>`: the rest is its value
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
                        if offset == flags.count - 1 { index += 1 }   // `-u <upstream>`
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
                } else if argument.hasPrefix("-"), argument.count > 1,
                          argument.dropFirst().allSatisfy({ $0 == "f" })
                {
                    return nil
                }
            }
            return worktreeRemove
        default:
            return nil
        }
    }

    /// The `shallowWritingFlags` entry that an option of `rest` is, or abbreviates (git accepts an unambiguous prefix of
    /// a long option; an ambiguous one git refuses anyway). The values of `-m`, `--message`, `-F` and `--file` are
    /// skipped; nothing after `--` is looked at.
    static func shallowFlag(_ rest: [String]) -> String? {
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
            if let exact = HostGitProfile.shallowWritingFlags.first(where: { $0 == name }) { return exact }
            if name.count >= 4,
               let abbreviated = HostGitProfile.shallowWritingFlags.first(where: { $0.hasPrefix(name) })
            {
                return abbreviated
            }
        }
        return nil
    }
}

/// `commit`'s arguments after the verb, as git's option parser reads them.
private struct CommitArguments {
    private(set) var refused: String?
    private(set) var allowEmpty = false
    private(set) var pathspecFromFile = false
    private(set) var paths: [String] = []

    private struct LongOption {
        let name: String
        let takesValue: Bool
        let refused: String?
    }

    /// The refused long options, and the refusal each is.
    private static let refusedLong: [LongOption] = [
        LongOption(name: "--all", takesValue: false, refused: "commit --all"),
        LongOption(name: "--include", takesValue: false, refused: "commit --include"),
        LongOption(name: "--interactive", takesValue: false, refused: "commit --interactive"),
        LongOption(name: "--patch", takesValue: false, refused: "commit --patch"),
        LongOption(name: "--amend", takesValue: false, refused: "commit --amend"),
        LongOption(name: "--dry-run", takesValue: false, refused: "commit --dry-run"),
        LongOption(name: "--fixup", takesValue: true, refused: "commit --fixup"),
        LongOption(name: "--squash", takesValue: true, refused: "commit --squash"),
        LongOption(name: "--reuse-message", takesValue: true, refused: "commit --reuse-message"),
        LongOption(name: "--reedit-message", takesValue: true, refused: "commit --reedit-message"),
    ]

    /// Long options whose value is the next argument when written without `=`.
    private static let valueLong: [String] = [
        "--message", "--file", "--template", "--author", "--date", "--cleanup", "--trailer", "--pathspec-from-file",
    ]

    /// Long options without a separate value (`--untracked-files` and `--gpg-sign` take only an attached one).
    private static let flagLong: [String] = [
        "--pathspec-file-nul", "--only", "--allow-empty", "--allow-empty-message", "--signoff", "--no-signoff",
        "--no-verify", "--verify", "--edit", "--no-edit", "--quiet", "--verbose", "--untracked-files", "--short",
        "--branch", "--porcelain", "--long", "--null", "--status", "--no-status", "--gpg-sign", "--no-gpg-sign",
        "--no-post-rewrite", "--reset-author", "--ahead-behind", "--no-ahead-behind",
    ]

    private static let longOptions: [LongOption] = refusedLong
        + valueLong.map { LongOption(name: $0, takesValue: true, refused: nil) }
        + flagLong.map { LongOption(name: $0, takesValue: false, refused: nil) }

    /// Short options that refuse; that take a value (attached, or the next argument); that take only an attached value.
    private static let refusedShort: [Character: String] = [
        "a": "commit -a", "i": "commit -i", "p": "commit -p", "c": "commit -c", "C": "commit -C",
    ]
    private static let valueShort: Set<Character> = ["m", "F", "t"]
    private static let attachedValueShort: Set<Character> = ["u", "S"]

    init(_ rest: [String]) {
        var index = 0
        while index < rest.count {
            let argument = rest[index]
            index += 1
            if argument == "--" {
                paths.append(contentsOf: rest[index...])
                return
            }
            if argument.hasPrefix("--") {
                let name = String(argument.prefix { $0 != "=" })
                let exact = Self.longOptions.first { $0.name == name }
                // git accepts an unambiguous prefix of a long option; any refused option a prefix could name refuses.
                let candidates = exact.map { [$0] } ?? Self.longOptions.filter { $0.name.hasPrefix(name) }
                if let refusal = candidates.compactMap({ $0.refused }).first {
                    note(refusal)
                    continue
                }
                guard candidates.count == 1, let option = candidates.first else { continue }
                if option.name == "--allow-empty" { allowEmpty = true }
                if option.name == "--pathspec-from-file" { pathspecFromFile = true }
                if option.takesValue && !argument.contains("=") { index += 1 }
            } else if argument.hasPrefix("-"), argument.count > 1 {
                let flags = Array(argument.dropFirst())
                for (offset, flag) in flags.enumerated() {
                    if let refusal = Self.refusedShort[flag] {
                        note(refusal)
                        break
                    }
                    if Self.valueShort.contains(flag) {
                        if offset == flags.count - 1 { index += 1 }   // the value is the next argument
                        break
                    }
                    if Self.attachedValueShort.contains(flag) { break }
                }
            } else {
                paths.append(argument)
            }
        }
    }

    private mutating func note(_ refusal: String) {
        if refused == nil { refused = refusal }
    }
}

// MARK: - Private: the replay

/// A listing's values per key, compared byte for byte (String equality would fold Unicode equivalents).
private struct KeyedValues {
    private(set) var order: [[UInt8]] = []
    private var valuesByKey: [[UInt8]: [String?]] = [:]
    private var spellings: [[UInt8]: String] = [:]

    init(_ entries: [HostGitKeyValue]) {
        for entry in entries {
            let key = Array(entry.key.utf8)
            if valuesByKey[key] == nil {
                order.append(key)
                valuesByKey[key] = []
                spellings[key] = entry.key
            }
            valuesByKey[key]?.append(entry.value)
        }
    }

    func contains(_ key: [UInt8]) -> Bool { valuesByKey[key] != nil }
    func values(of key: [UInt8]) -> [String?] { valuesByKey[key] ?? [] }
    func spelling(of key: [UInt8]) -> String? { spellings[key] }

    /// Same length, and each pair both valueless or both with byte-equal values (`nil` never equals `""`).
    static func sameValues(_ left: [String?], _ right: [String?]) -> Bool {
        guard left.count == right.count else { return false }
        for (a, b) in zip(left, right) {
            switch (a, b) {
            case (nil, nil): continue
            case (let a?, let b?): if Array(a.utf8) != Array(b.utf8) { return false }
            default: return false
            }
        }
        return true
    }
}

/// Subsections of a listing, for the rename and removal rules.
private enum ReplaySections {
    /// `listing` has a key of `section` (folded) whose subsection is exactly `subsection`.
    static func has(_ listing: [HostGitKeyValue], section: String, subsection: String) -> Bool {
        let section = ASCII.lowercased(Array(section.utf8))
        let subsection = Array(subsection.utf8)
        return listing.contains { entry in
            guard let key = ConfigKey(entry.key) else { return false }
            return key.section == section && key.subsection == subsection
        }
    }

    /// `remote.old` as (folded section, subsection bytes).
    static func split(_ section: String) -> (section: [UInt8], subsection: [UInt8])? {
        let bytes = Array(section.utf8)
        guard let dot = bytes.firstIndex(of: UInt8(ascii: ".")) else { return nil }
        return (ASCII.lowercased(Array(bytes[..<dot])), Array(bytes[(dot + 1)...]))
    }

    /// `listing` as `--rename-section` and `--remove-section` leave a file: each renamed subsection's keys under the new
    /// name, each removed subsection's keys gone.
    static func applying(renames: [HostGitSectionRename], removals: [String], to listing: [HostGitKeyValue])
        -> [HostGitKeyValue]
    {
        let removed = removals.compactMap { ReplaySections.split($0) }
        let moved = renames.compactMap { rename in
            ReplaySections.split(rename.from).map { (from: $0, to: rename.to) }
        }
        var result: [HostGitKeyValue] = []
        for entry in listing {
            guard let key = ConfigKey(entry.key) else {
                result.append(entry)
                continue
            }
            if removed.contains(where: { $0.section == key.section && $0.subsection == key.subsection }) { continue }
            if let rename = moved.first(where: { $0.from.section == key.section && $0.from.subsection == key.subsection }) {
                let name = String(decoding: key.name, as: UTF8.self)
                result.append(HostGitKeyValue(key: rename.to + "." + name, value: entry.value))
                continue
            }
            result.append(entry)
        }
        return result
    }
}

private enum ReplaySteps {
    static let configReadLimit = 1 << 20
    static let copyReadLimit = 4 << 20

    /// git's lock on `config`, retried every 50 ms for up to two seconds without blocking a thread.
    static func takeConfigLock(in common: Int32) async -> Int32? {
        let deadline = Date().addingTimeInterval(2)
        while true {
            do {
                return try HostGitDescriptorFiles.lock(named: "config", in: common, retryFor: 0)
            } catch let failure as SessionFileOpen.Failure where failure.code == EEXIST {
                guard Date() < deadline else { return nil }
                try? await Task.sleep(nanoseconds: 50_000_000)
            } catch {
                return nil
            }
        }
    }

    /// The argument lists for `plan`. With `current` (the copy's listing), a rename, removal or unset of something the
    /// copy does not hold is left out (git refuses those: exit 128 and 5), and a change holding a valueless entry is
    /// applied as `--add` of the values appended after the copy's own, or the result is nil (give up; H3-D88). Without
    /// `current`, nothing is left out and such a change has no argument list.
    static func arguments(_ plan: HostGitReplayPlan, configFile: String, current: [HostGitKeyValue]?) -> [[String]]? {
        let base = ["config", "--file", configFile]
        var result: [[String]] = []
        var state = current
        for rename in plan.renames {
            if let listing = state {
                guard let parts = ReplaySections.split(rename.from),
                      ReplaySections.has(listing, section: String(decoding: parts.section, as: UTF8.self),
                                         subsection: String(decoding: parts.subsection, as: UTF8.self))
                else { continue }
                state = ReplaySections.applying(renames: [rename], removals: [], to: listing)
            }
            result.append(base + ["--rename-section", rename.from, rename.to])
        }
        for removal in plan.removals {
            if let listing = state {
                guard let parts = ReplaySections.split(removal),
                      ReplaySections.has(listing, section: String(decoding: parts.section, as: UTF8.self),
                                         subsection: String(decoding: parts.subsection, as: UTF8.self))
                else { continue }
                state = ReplaySections.applying(renames: [], removals: [removal], to: listing)
            }
            result.append(base + ["--remove-section", removal])
        }
        for change in plan.changes {
            let present: [String?]? = state.map { KeyedValues($0).values(of: Array(change.key.utf8)) }
            if change.values.contains(where: { $0 == nil }) {
                guard let present else { continue }
                guard present.count <= change.values.count,
                      KeyedValues.sameValues(present, Array(change.values.prefix(present.count)))
                else { return nil }
                var appended: [String] = []
                for value in change.values.dropFirst(present.count) {
                    guard let value else { return nil }
                    appended.append(value)
                }
                for value in appended { result.append(base + ["--add", change.key, value]) }
                continue
            }
            let values = change.values.compactMap { $0 }
            guard let first = values.first else {
                if let present, present.isEmpty { continue }
                result.append(base + ["--unset-all", change.key])
                continue
            }
            // `--replace-all` with no value pattern replaces every entry of the key, a valueless one included, and adds
            // the key when it is absent; a value that starts with `-` is taken as a value (the key comes first).
            result.append(base + ["--replace-all", change.key, first])
            for value in values.dropFirst() { result.append(base + ["--add", change.key, value]) }
        }
        return result
    }
}

/// The two narrowings of a journaled call's plan (`HostGitProfile.applyReplay(_:before:…)`).
private enum ReplayNarrowing {
    /// The builder's `isCarriedFromRepository`: carried, not a user-files-only key, not `init.*`, not `core.bare`, and
    /// (round 6f, D-3) not a key of a remote whose name starts with `-`.
    static func isCarriedFromRepository(_ key: String) -> Bool {
        guard HostGitProfileKeys.isCarried(key), let parsed = ConfigKey(key) else { return false }
        if parsed.section == Array("init".utf8) { return false }
        if parsed.section == Array("core".utf8), parsed.subsection == nil, parsed.name == Array("bare".utf8) {
            return false
        }
        // Round 6f (D-3, the package's twin fix in h3-sdk-fix-6-r2): git passes a remote's name to `fetch`, `push` and
        // `remote` as an argument, so a name that starts with `-` is an option there; no key of such a remote is carried
        // (the builder keeps `promisor` and `partialclonefilter` for its hard guard, which refuses the whole profile;
        // a replay never writes either back for such a remote).
        if parsed.section == Array("remote".utf8), let remote = parsed.subsection, remote.first == UInt8(ascii: "-") {
            return false
        }
        return !HostGitProfileKeys.userFilesOnly.contains {
            HostGitProfileKeys.matches($0, key: key, caseInsensitiveSubsection: true)
        }
    }

    /// `plan` with only the changes of keys carried from a repository (review 5, N7).
    static func carriedFromRepository(_ plan: HostGitReplayPlan) -> HostGitReplayPlan {
        HostGitReplayPlan(
            renames: plan.renames, removals: plan.removals,
            changes: plan.changes.filter { isCarriedFromRepository($0.key) })
    }

    /// Round 6h (review Y, Y6g-1; H3-D167): `listing` with every `remote.<n>.url` after the first of its remote left out,
    /// in the listing's order: the builder's first-URL rule (`HostGitReadRepository`'s `keepingFirstRemoteURL`, copied
    /// here rather than called across files). Remotes as git matches them: section and name ASCII-folded (`ConfigKey`),
    /// the subsection by bytes. Every other entry is kept as it is.
    static func firstRemoteURLs(_ listing: [HostGitKeyValue]) -> [HostGitKeyValue] {
        let remote = Array("remote".utf8)
        let url = Array("url".utf8)
        var remotesWithURL = Set<[UInt8]>()
        return listing.filter { entry in
            guard let key = ConfigKey(entry.key), key.section == remote, key.name == url, let subsection = key.subsection
            else { return true }
            return remotesWithURL.insert(subsection).inserted
        }
    }

    /// The three-way rule against `current`, the listing of `<C>/config` read under its lock (round 6h: reduced by
    /// `firstRemoteURLs` for a non-exempt profile, the caller's choice). A key is compared byte for byte as git lists it
    /// (section and name in lower case, the subsection as written), in all three listings.
    static func threeWay(_ plan: HostGitReplayPlan, before: [HostGitKeyValue], current: [HostGitKeyValue])
        -> (plan: HostGitReplayPlan, alreadyPresent: Int, contradicted: Int)
    {
        let moved = (plan.renames.map(\.to) + plan.removals).compactMap { ReplaySections.split($0) }
        let now = KeyedValues(current)
        let then = KeyedValues(before)
        var kept: [HostGitConfigChange] = []
        var alreadyPresent = 0
        var contradicted = 0
        for change in plan.changes {
            if let key = ConfigKey(change.key),
               moved.contains(where: { $0.section == key.section && $0.subsection == key.subsection })
            {
                kept.append(change)
                continue
            }
            let bytes = Array(change.key.utf8)
            let present = now.values(of: bytes)
            if KeyedValues.sameValues(present, change.values) {
                alreadyPresent += 1
            } else if KeyedValues.sameValues(present, then.values(of: bytes)) {
                kept.append(change)
            } else {
                contradicted += 1
            }
        }
        return (HostGitReplayPlan(renames: plan.renames, removals: plan.removals, changes: kept), alreadyPresent, contradicted)
    }
}

/// `git config --null --list` output, by H3-D88's rule (the same as `HostGitReadRepository.parseListing`): an entry is
/// split at its first newline only when it has one, and an entry with none is valueless.
private enum ConfigListing {
    static func parse(_ output: [UInt8]) -> [HostGitKeyValue] {
        output.split(separator: 0, omittingEmptySubsequences: true).map { entry in
            guard let newline = entry.firstIndex(of: 0x0A) else {
                return HostGitKeyValue(key: String(decoding: entry, as: UTF8.self), value: nil)
            }
            return HostGitKeyValue(
                key: String(decoding: entry[..<newline], as: UTF8.self),
                value: String(decoding: entry[(newline + 1)...], as: UTF8.self))
        }
    }
}

// MARK: - Private: pointers and the config.worktree copy

private enum PointerText {
    /// `path` standardised by bytes (round 6d, item 12: `HostPathBytes.lexical`, cut at 0x2F only); nil when a `..`
    /// would climb above the start or the path holds a NUL (the old normaliser clamped at `/` and cut at clusters).
    static func lexical(_ path: String) -> String? {
        HostPathBytes.lexical(path)
    }

    /// The absolute path of a `gitdir: <path>` file, as git reads one (trailing CR and LF dropped), standardised; nil
    /// for content that is not valid UTF-8 (never a U+FFFD substitute) or a path `lexical` refuses.
    static func target(_ content: [UInt8]) -> String? {
        var bytes = content[...]
        while let last = bytes.last, last == 0x0A || last == 0x0D { bytes = bytes.dropLast() }
        let prefix = Array("gitdir: ".utf8)
        guard bytes.starts(with: prefix), !bytes.contains(0), !bytes.contains(0x0A), !bytes.contains(0x0D),
              let path = HostPathBytes.validUTF8(bytes.dropFirst(prefix.count)),
              path.utf8.first == HostPathBytes.slash
        else { return nil }
        return lexical(path)
    }

    /// `<n>` when `target` is `<directory>/worktrees/<n>` with `<n>` one component (by bytes).
    static func adminName(_ target: String, under directory: String) -> String? {
        guard let base = lexical(directory) else { return nil }
        let prefix = Array(((base == "/" ? "" : base) + "/worktrees/").utf8)
        let bytes = Array(target.utf8)
        guard bytes.count > prefix.count, bytes.starts(with: prefix) else { return nil }
        let rest = bytes[prefix.count...]
        guard !rest.contains(UInt8(ascii: "/")) else { return nil }
        return String(decoding: rest, as: UTF8.self)
    }

    /// `<s>` when `target` is `<folder>/<s>/worktrees/<n>` with `<s>` and `<n>` one component each.
    static func profileName(_ target: String, under folder: String) -> String? {
        guard let base = lexical(folder) else { return nil }
        let prefix = Array(((base == "/" ? "" : base) + "/").utf8)
        let bytes = Array(target.utf8)
        guard bytes.count > prefix.count, bytes.starts(with: prefix) else { return nil }
        let parts = bytes[prefix.count...].split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, Array(parts[1]) == Array("worktrees".utf8), !parts[2].isEmpty
        else { return nil }
        return String(decoding: parts[0], as: UTF8.self)
    }
}

/// git's `copy_filtered_worktree_config` (`builtin/worktree.c`, read at v2.56.1), made by the fix-up because git through
/// the profile never sees `extensions.worktreeConfig`.
private enum WorktreeConfigCopy {
    static func copy(location: HostGitLocation, adminName: String, backLink: String) throws {
        guard HostGitLocationResolver.checkCommonDirectoryChildren(location.commonDirectory) == nil else { return }
        let common = try HostGitDescriptorFiles.openDirectory(location.commonDirectory, expected: nil)
        defer { HostGitDescriptorFiles.close(common) }
        // git copies only when `extensions.worktreeConfig` is true in the repository's config.
        let config = [UInt8](try HostGitDescriptorFiles.readRegularFile(
            named: "config", in: common, limit: ReplaySteps.configReadLimit))
        guard let parsedConfig = ConfigFileText(config), parsedConfig.worktreeConfigEnabled else { return }

        let worktrees = try HostGitDescriptorFiles.openDirectory(named: "worktrees", in: common)
        defer { HostGitDescriptorFiles.close(worktrees) }
        // The calling git directory's own file: `<T>/config.worktree`, or `<C>/config.worktree` for the main checkout.
        let source: Data
        do {
            if location.isLinkedWorktree {
                guard let gitDirectory = PointerText.lexical(location.gitDirectory),
                      let caller = PointerText.adminName(gitDirectory, under: location.commonDirectory)
                else { return }
                let callerDirectory = try HostGitDescriptorFiles.openDirectory(named: caller, in: worktrees)
                defer { HostGitDescriptorFiles.close(callerDirectory) }
                source = try HostGitDescriptorFiles.readRegularFile(
                    named: "config.worktree", in: callerDirectory, limit: ReplaySteps.configReadLimit)
            } else {
                source = try HostGitDescriptorFiles.readRegularFile(
                    named: "config.worktree", in: common, limit: ReplaySteps.configReadLimit)
            }
        } catch let failure as SessionFileOpen.Failure where failure.code == ENOENT {
            return   // git copies only an existing file
        }
        guard let parsedSource = ConfigFileText([UInt8](source)) else { return }

        // Only into the admin directory whose `gitdir` names the path the app passed.
        let admin = try HostGitDescriptorFiles.openDirectory(named: adminName, in: worktrees)
        defer { HostGitDescriptorFiles.close(admin) }
        var gitdir = [UInt8](try HostGitDescriptorFiles.readRegularFile(
            named: "gitdir", in: admin, limit: HostGitLocationResolver.pointerReadLimit))
        while let last = gitdir.last, last == 0x0A || last == 0x0D { gitdir.removeLast() }
        guard let gitdirText = HostPathBytes.validUTF8(gitdir) else { return }
        let resolved = gitdirText.utf8.first == HostPathBytes.slash
            ? PointerText.lexical(gitdirText)
            : PointerText.lexical(location.commonDirectory + "/worktrees/" + adminName + "/" + gitdirText)
        guard let resolved, let expected = PointerText.lexical(backLink),
              Array(resolved.utf8) == Array(expected.utf8)
        else { return }
        // Created as git creates it (0666 under the umask), not as an app-private file (integration round 4a, N3).
        try HostGitDescriptorFiles.replaceFile(
            named: "config.worktree", in: admin, contents: Data(parsedSource.filteredForNewWorktree()), newFileMode: 0o666)
    }
}

/// A git config file, parsed as git's `config.c` reads one, keeping where each entry lies so that entries can be dropped
/// from the text. Used for two reads only: `extensions.worktreeConfig`, and the `config.worktree` copy's filter.
private struct ConfigFileText {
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
        var parser = ConfigParser(bytes)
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
        let text = String(decoding: ASCII.lowercased(value), as: UTF8.self)
        switch text {
        case "true", "yes", "on": return true
        case "false", "no", "off", "": return false
        default: return Int(text).map { $0 != 0 }
        }
    }
}

/// The reader behind `ConfigFileText`: sections (`[s]`, `[s "sub"]`, the legacy `[s.sub]`), entries, quoting, escapes,
/// continuation lines and comments, as `config.c` parses them; nil for anything git would refuse.
private struct ConfigParser {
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

    mutating func parseAll() -> [ConfigFileText.Entry]? {
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { position = 3 }   // a UTF-8 byte order mark, as git skips it
        var entries: [ConfigFileText.Entry] = []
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
                section = ASCII.lowercased(Array(name[..<dot]))
                subsection = ASCII.lowercased(Array(name[(dot + 1)...]))
            } else {
                section = ASCII.lowercased(name)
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
            section = ASCII.lowercased(name)
            subsection = sub
        } else {
            return false
        }
        guard !section.isEmpty else { return false }
        headerLine = line
        headerEnd = position
        return true
    }

    private mutating func parseEntry() -> ConfigFileText.Entry? {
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
        return ConfigFileText.Entry(
            section: section, subsection: subsection, name: ASCII.lowercased(name), value: value,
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

// MARK: - Private: the journal and the launch step

private struct JournalValue: Codable {
    let key: String
    let value: String?
}

private struct JournalEntry: Codable {
    let commonDirectory: String
    let verb: String
    let arguments: [String]
    let profileDirectory: String
    let before: [JournalValue]
}

private enum JournalFiles {
    static let readLimit = 16 << 20

    static func folder(dataRoot: URL) -> String {
        ProfilePaths.hostGitFolder(dataRoot: dataRoot) + "/journal"
    }
}

private enum LaunchSteps {
    /// What one repository's launch recovery did, for LOG2 or LOG18.
    private enum Outcome: Sendable {
        case refused(String)
        case done(replay: String, replayed: Int, fixed: Int)
    }

    /// `completePendingReplay`, with the number of keys the replay applied (LOG18 `replayed=`).
    static func completePendingReplay(
        location: HostGitLocation, identity: HostGitLocationIdentity, dataRoot: URL,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async -> (replay: String, replayed: Int) {
        guard let entry = HostGitReplayJournal.pending(commonDirectory: location.commonDirectory, dataRoot: dataRoot)
        else { return ("none", 0) }
        defer { HostGitReplayJournal.clear(commonDirectory: location.commonDirectory, dataRoot: dataRoot) }
        // Round 6h (the supervisor's item from the 1b reading of the replay journal): the `S` read here is RECOMPUTED by
        // the app from the repository the entry names, with the builder's own function, never taken from the entry. An
        // entry whose recorded folder is none of this repository's `S` replays nothing; it is logged once (no path) and
        // cleared as every other entry this completion cannot replay (`lost`).
        guard let profileDirectory = Self.recomputedProfileDirectory(
            recorded: entry.profileDirectory, location: location, identity: identity, dataRoot: dataRoot)
        else {
            let hash = HostGitNotices.repositoryHash(commonDirectory: location.commonDirectory)
            HostGitNotices.log(
                "hostgit.profile.replay repo=\(hash) verb=journal refused=profile-directory",
                dedupeKey: "replay-journal-profile|\(hash)")
            return ("lost", 0)
        }
        guard let cwd = try? HostGitExecutables.emptyWorkingDirectory() else { return ("lost", 0) }
        let after: [HostGitKeyValue]
        do {
            after = ConfigListing.parse(Array(try await probe(
                ["config", "--file", profileDirectory + "/config", "--null", "--list"], cwd).utf8))
        } catch {
            return ("lost", 0)
        }
        let plan = HostGitProfile.replayPlan(
            before: entry.before, after: after, verb: entry.verb, arguments: entry.arguments)
        if plan.isEmpty { return ("none", 0) }
        // The same narrowings as the runner's replay (delta review 5, N2): keys carried from a repository only, and the
        // three-way rule under `config.lock` against the journal's before-listing, which is exactly the list the runner
        // compares with (an entry of any earlier build of this branch holds it in the same field, with the same meaning).
        let outcome: (installed: Bool, applied: Int, alreadyPresent: Int, contradicted: Int)
        do {
            outcome = try await HostGitProfile.applyReplay(
                plan, before: entry.before, location: location, identity: identity, dataRoot: dataRoot, probe: probe)
        } catch {
            return ("lost", 0)
        }
        if outcome.alreadyPresent + outcome.contradicted > 0 {
            HostGitNotices.log(
                "hostgit.profile.replay repo=\(HostGitNotices.repositoryHash(commonDirectory: location.commonDirectory)) "
                    + "verb=launch unattributed=\(outcome.alreadyPresent) contradicted=\(outcome.contradicted)",
                dedupeKey: nil)
        }
        // Round 6i (review Y §7 X1, as the runner's replay): a contradicted change makes the answer `lost` even when
        // another change applied. Only LOG18 reads this value here (no text, no throw).
        return GitRunner.replayAnswer(
            installed: outcome.installed, applied: outcome.applied, contradicted: outcome.contradicted,
            renamesOrRemovals: !plan.renames.isEmpty || !plan.removals.isEmpty)
    }

    /// Round 6h (the supervisor's item; the 1b reading's §4 item 5): the `S` of `location`'s repository that a journal
    /// entry recorded as `recorded`, as the app computes it, or nil. The candidates are the repository's own `S` by
    /// `HostGitProfile.profileDirectory(commonDirectory:adminDirectoryName:dataRoot:)`, the builder's function: the main
    /// one, and one per name listed in `<C>/worktrees` (through a descriptor of C opened with `identity.common`, and of
    /// `worktrees` checked against `identity.commonChildren["worktrees"]` when the identity holds it), since an entry of a
    /// call in one linked worktree may be completed from another location of the same repository. The candidate equal to
    /// `recorded` by bytes is returned: always a path under this repository's own folder in the data root, whatever the
    /// entry says. A listing that fails leaves only the main candidate. Pure path arithmetic but for that listing.
    ///
    /// Round 6i (review Y, Y6h-5): NO listing. The `<C>/worktrees` listing is agent-writable (it decided which candidates
    /// existed), and an honest entry of a linked worktree whose admin folder was renamed or removed since was refused.
    /// The answer is now the app's own path arithmetic alone: `recorded` is accepted exactly when it equals
    /// `ProfilePaths.repositoryFolder(commonDirectory:dataRoot:) + "/main"`, or that folder + `/` + one leaf of the form
    /// `wt-<16 lowercase hex>` (`ProfilePaths.isWorktreeLeaf`, the only form the builder makes for a linked worktree). Any
    /// such path lies in this repository's own folder in the data root, which only the app writes. `identity` is no longer
    /// read (kept for the caller's signature). Pure.
    static func recomputedProfileDirectory(
        recorded: String, location: HostGitLocation, identity: HostGitLocationIdentity, dataRoot: URL
    ) -> String? {
        let folder = ProfilePaths.repositoryFolder(commonDirectory: location.commonDirectory, dataRoot: dataRoot)
        let wanted = Array(recorded.utf8)
        let main = folder + "/" + ProfilePaths.leaf(adminDirectoryName: nil)
        if Array(main.utf8) == wanted { return main }
        let prefix = Array((folder + "/").utf8)
        guard wanted.count > prefix.count, wanted.starts(with: prefix) else { return nil }
        let leaf = String(decoding: wanted[prefix.count...], as: UTF8.self)
        guard ProfilePaths.isWorktreeLeaf(leaf) else { return nil }
        let candidate = folder + "/" + leaf
        return Array(candidate.utf8) == wanted ? candidate : nil
    }

    /// The main checkout whose common directory is `<root>/.git`; nil for any other recorded form.
    static func workTree(ofCommonDirectory common: String) -> String? {
        // By bytes (round 6d): the last component exactly `.git`, and something above it.
        guard let lexical = PointerText.lexical(common),
              HostPathBytes.same(HostPathBytes.lastComponent(lexical), ".git"),
              let parent = HostPathBytes.parent(lexical), !HostPathBytes.same(parent, "/")
        else { return nil }
        return parent
    }

    /// One repository: resolved; then, under its lock, resolved again, its pending replay completed and its worktrees'
    /// pointers fixed. Returns the common directory handled (nil when refused or already handled).
    static func recover(
        workTree: String, worktreePaths: [String], skipping handled: Set<String>, trust: HostGitTrustSnapshot,
        dataRoot: URL, probe: @escaping @Sendable ([String], String) async throws -> String
    ) async -> String? {
        let location: HostGitLocation
        switch HostGitLocationResolver.checkWorkTree(workTree, trust: trust) {
        case .failure(let refusal):
            let lexical = PointerText.lexical(workTree) ?? workTree
            let hash = HostGitNotices.repositoryHash(commonDirectory: lexical + "/.git")
            logRefusal(code: refusal.logCode, hash: hash)
            return nil
        case .success(let resolved):
            location = resolved
        }
        guard !handled.contains(location.commonDirectory) else { return nil }
        let hash = HostGitNotices.repositoryHash(commonDirectory: location.commonDirectory)
        let key = HostGitProfile.repositoryKey(commonDirectory: location.commonDirectory)
        // Under the repository's in-process lock and then `P/.lock` (the cross-process half, round 4a), tried once: another
        // app process holding it is inside a call of this repository, and a pending entry is then most likely that call's
        // own. The repository is skipped (one `hostgit.profile.busy` line) and its next call completes what is pending.
        let lock = HostGitRepositoryLock.forRepository(hash: key)
        guard let outcome = try? await lock.withLock(
            dataRoot: dataRoot, site: "launch", bound: 0, { () async -> Outcome in
            // Under the lock the location is taken again; one that changed since is skipped as refused.
            let again = HostGitLocationResolver.checkWorkTree(workTree, trust: trust)
            guard case .success(let current) = again else {
                if case .failure(let refusal) = again { return .refused(refusal.logCode) }
                return .refused(HostGitLocationRefusal.pointerMismatch.logCode)
            }
            guard current == location, let identity = HostGitLocationResolver.identity(of: current) else {
                return .refused(HostGitLocationRefusal.pointerMismatch.logCode)
            }
            let replay = await completePendingReplay(
                location: current, identity: identity, dataRoot: dataRoot, probe: probe)
            var fixed = 0
            for path in worktreePaths {
                if (try? HostGitProfile.fixUpWorktreeAtLaunch(
                    location: current, path: path, dataRoot: dataRoot, trust: trust)) == true
                {
                    fixed += 1
                }
            }
            return .done(replay: replay.replay, replayed: replay.replayed, fixed: fixed)
        })
        else { return nil }
        switch outcome {
        case .refused(let code):
            logRefusal(code: code, hash: hash)
            return nil
        case .done(let replay, let replayed, let fixed):
            HostGitNotices.log(
                "hostgit.profile.after repo=\(hash) verb=launch replayed=\(replayed) replay=\(replay) "
                    + "fixedPointers=\(fixed) links=ok head=ok pruned=0",
                dedupeKey: nil)
            return location.commonDirectory
        }
    }

    /// LOG2, de-duplicated per repository and reason (3.13).
    private static func logRefusal(code: String, hash: String) {
        HostGitNotices.log(
            "hostgit.location.refused repo=\(hash) verb=launch reason=\(code)", dedupeKey: "\(hash)|\(code)")
    }
}

private extension HostGitLocationRefusal {
    /// LOG2's `reason=` code: the refusal's own detail code (round 6d: one code per cause, `detailCode` in
    /// `HostGitTypes.swift`, so the six new cases have theirs and no switch here can fall behind the enum).
    var logCode: String {
        detailCode
    }
}
