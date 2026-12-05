import Foundation
import Testing

@testable import NucleicCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// Part R1 of slice H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.12.2, 3.6.5, 3.6.6, 3.11 and 5.4 R1):
// the app-owned directory `S`. Three suites, grouped by what they reach:
// - `HostGitReadRepositoryTextTests`: R1's pure functions and `HostGitRepositoryLock`, plus real git reading back the
//   texts those functions write (part A's types only; no other part).
// - `HostGitReadRepositoryBuilderTests`: the builder, the no-location file and the launch sweep with real git in throwaway
//   repositories (parts A, B, C and R6).
// - Nothing here goes through the app's runner (part D): the builder's probe is a test probe that runs git directly with
//   a test-owned global config and no system config.
// Real git runs only in folders under a fresh temporary directory; marker programs only append a word to a file there.

// MARK: - Suite 1: the texts and the lock (reaches part A's types only)

@Suite("Host git app-owned profile: texts and lock")
struct HostGitReadRepositoryTextTests {
    @Test func quotedValueEscapesAsGitReads() {
        #expect(HostGitReadRepository.quotedValue("plain") == "\"plain\"")
        #expect(HostGitReadRepository.quotedValue("") == "\"\"")
        #expect(HostGitReadRepository.quotedValue("a\\b\"c") == "\"a\\\\b\\\"c\"")
        #expect(HostGitReadRepository.quotedValue("l1\nl2\tx\u{8}y") == "\"l1\\nl2\\tx\\by\"")
        // A lone CR and a CR-LF keep their CR; the LF is escaped.
        #expect(HostGitReadRepository.quotedValue("a\rb\r\nc") == "\"a\rb\r\\nc\"")
        #expect(HostGitReadRepository.quotedValue("; # é") == "\"; # é\"")
        #expect(HostGitReadRepository.quotedValue("bad\u{0}value") == nil)
    }

    @Test func listingKeepsValuelessDistinctFromEmpty() {
        let bytes = Array("rerere.enabled\0core.autocrlf\n\0user.name\nA B\0multi.line\nl1\nl2\0cut.short\nno-nul".utf8)
        let entries = HostGitReadRepository.parseListing(bytes)
        #expect(entries == [
            HostGitKeyValue(key: "rerere.enabled", value: nil),
            HostGitKeyValue(key: "core.autocrlf", value: ""),
            HostGitKeyValue(key: "user.name", value: "A B"),
            HostGitKeyValue(key: "multi.line", value: "l1\nl2"),
        ])
        let valueless = [HostGitKeyValue(key: "rerere.enabled", value: nil)]
        let empty = [HostGitKeyValue(key: "rerere.enabled", value: "")]
        #expect(HostGitReadRepository.readBackMatches(listing: valueless, intended: valueless))
        #expect(!HostGitReadRepository.readBackMatches(listing: valueless, intended: empty))
        #expect(!HostGitReadRepository.readBackMatches(listing: empty, intended: valueless))
    }

    @Test func readBackComparesBytesAndOrder() {
        let a = HostGitKeyValue(key: "user.name", value: "Zo\u{E9}")            // precomposed
        let b = HostGitKeyValue(key: "user.name", value: "Zoe\u{301}")          // decomposed: equal as String, not as bytes
        let c = HostGitKeyValue(key: "core.eol", value: "lf")
        #expect(HostGitReadRepository.readBackMatches(listing: [a, c], intended: [a, c]))
        #expect(!HostGitReadRepository.readBackMatches(listing: [b, c], intended: [a, c]))
        #expect(!HostGitReadRepository.readBackMatches(listing: [c, a], intended: [a, c]))
        #expect(!HostGitReadRepository.readBackMatches(listing: [a], intended: [a, c]))
        #expect(!HostGitReadRepository.readBackMatches(listing: [a, c, c], intended: [a, c]))
    }

    @Test func requiredMarkerForEveryRepositoryFilter() {
        let entries = [
            HostGitKeyValue(key: "filter.crypt.clean", value: "x"), HostGitKeyValue(key: "filter.crypt.smudge", value: "y"),
            HostGitKeyValue(key: "filter.lfs.required", value: "true"), HostGitKeyValue(key: "filter.Nb.Strip.clean", value: "z"),
            HostGitKeyValue(key: "filter.only.required", value: nil), HostGitKeyValue(key: "filter.plain", value: "no subsection"),
            HostGitKeyValue(key: "diff.crypt.textconv", value: "w"), HostGitKeyValue(key: "FILTER.upper.clean", value: "u"),
        ]
        #expect(HostGitReadRepository.requiredFilterNames(entries, lfsDefinedElsewhere: false)
            == ["crypt", "lfs", "Nb.Strip", "only", "upper"])
        #expect(HostGitReadRepository.requiredFilterNames(entries, lfsDefinedElsewhere: true)
            == ["crypt", "Nb.Strip", "only", "upper"])
        #expect(HostGitReadRepository.requiredFilterNames([], lfsDefinedElsewhere: false).isEmpty)
    }

    @Test func configTextHasOnlyCopiedKeys() throws {
        let carried = [
            HostGitKeyValue(key: "core.repositoryformatversion", value: "0"),
            HostGitKeyValue(key: "remote.origin.url", value: "https://example.invalid/r.git"),
            HostGitKeyValue(key: "user.name", value: "Someone"),
        ]
        let text = try HostGitReadRepository.configText(
            carried: carried, exemptEntries: [], isBare: false, includesWorktreeKeys: false)
        #expect(text == "[core]\n\tbare = \"false\"\n[core]\n\trepositoryformatversion = \"0\"\n"
            + "[remote \"origin\"]\n\turl = \"https://example.invalid/r.git\"\n[user]\n\tname = \"Someone\"\n")
        let bare = try HostGitReadRepository.configText(carried: [], exemptEntries: [], isBare: true, includesWorktreeKeys: false)
        #expect(bare == "[core]\n\tbare = \"true\"\n")
        let included = try HostGitReadRepository.configText(
            carried: [], exemptEntries: [], isBare: false, includesWorktreeKeys: true)
        #expect(included.hasSuffix("[include]\n\tpath = \"\(HostGitReadRepository.worktreeKeysFileName)\"\n"))
    }

    @Test func programKeysNeverCopied() {
        let programKeys = [
            "core.fsmonitor", "core.hooksPath", "core.editor", "core.pager", "core.askPass", "core.sshCommand",
            "core.gitProxy", "core.alternateRefsCommand", "core.worktree", "core.bare", "hook.pre-commit.command",
            "hook.x.event", "filter.crypt.clean", "filter.crypt.required", "merge.ours.driver", "diff.external",
            "diff.evil.textconv", "diff.evil.command", "gpg.program", "gpg.ssh.program", "credential.helper",
            "credential.https://h.example.helper", "sequence.editor", "trailer.sign.cmd", "alias.st",
            "uploadpack.packObjectsHook", "receive.procReceiveRefs", "remote.origin.uploadpack", "remote.origin.receivepack",
            "remote.origin.vcs", "remote.origin.proxy", "submodule.s.update", "lfs.extension.x.clean",
            "lfs.customtransfer.x.path", "lfs.standalonetransferagent", "pull.twohead", "pull.octopus",
            "branch.main.mergeOptions", "worktree.useRelativePaths", "include.path", "includeIf.gitdir:/x.path",
            "extensions.worktreeConfig", "gc.recentObjectsHook", "interactive.diffFilter", "pager.log", "ssh.variant",
            "protocol.allow", "protocol.file.allow", "fetch.bundleURI", "commit.gpgSign", "tag.gpgSign", "push.gpgSign",
            "user.signingKey", "commit.template", "http.proxy", "http.https://h.example.cookieFile",
        ]
        for key in programKeys {
            let entry = [HostGitKeyValue(key: key, value: "/bin/marker")]
            #expect(throws: HostGitProfileFailure.unwritableEntry, "\(key) in S/config") {
                try HostGitReadRepository.configText(carried: entry, exemptEntries: [], isBare: false, includesWorktreeKeys: false)
            }
            #expect(throws: HostGitProfileFailure.unwritableEntry, "\(key) in config.worktree-carried") {
                try HostGitReadRepository.worktreeKeysText(entry)
            }
        }
        // `S/global` takes the user's `http.*` (3.12.2: from the user's files only) and nothing else of the list.
        for key in programKeys where !key.lowercased().hasPrefix("http.") {
            #expect(throws: HostGitProfileFailure.unwritableEntry, "\(key) in S/global") {
                try HostGitReadRepository.globalText(
                    carried: [HostGitKeyValue(key: key, value: "/bin/marker")], userDrivers: [], lfsFilter: [], exemptEntries: [])
            }
        }
    }

    @Test func exemptAndDriverEntriesOnlyInTheirSlots() throws {
        let e7 = [
            HostGitKeyValue(key: "core.sshCommand", value: "ssh -i k"), HostGitKeyValue(key: "credential.helper", value: "store"),
            HostGitKeyValue(key: "credential.https://h.example.helper", value: "x"), HostGitKeyValue(key: "gpg.program", value: "g"),
            HostGitKeyValue(key: "gpg.ssh.program", value: "s"), HostGitKeyValue(key: "gpg.ssh.defaultKeyCommand", value: "d"),
            HostGitKeyValue(key: "gpg.format", value: "ssh"), HostGitKeyValue(key: "user.signingKey", value: "k"),
            HostGitKeyValue(key: "commit.gpgSign", value: "true"), HostGitKeyValue(key: "tag.gpgSign", value: nil),
        ]
        let text = try HostGitReadRepository.configText(carried: [], exemptEntries: e7, isBare: false, includesWorktreeKeys: false)
        #expect(text.contains("[credential \"https://h.example\"]\n\thelper = \"x\"\n"))
        #expect(text.contains("[tag]\n\tgpgsign\n"))
        for key in ["core.fsmonitor", "filter.x.clean", "merge.x.driver", "core.hooksPath", "alias.x"] {
            #expect(throws: HostGitProfileFailure.unwritableEntry, "\(key) as an exempt entry") {
                try HostGitReadRepository.configText(
                    carried: [], exemptEntries: [HostGitKeyValue(key: key, value: "m")], isBare: false,
                    includesWorktreeKeys: false)
            }
        }
        let drivers = [
            HostGitKeyValue(key: "filter.crypt.clean", value: "c"), HostGitKeyValue(key: "filter.crypt.required", value: "true"),
            HostGitKeyValue(key: "merge.ours.driver", value: "true"), HostGitKeyValue(key: "merge.ours.name", value: "keep"),
        ]
        let lfs = [HostGitKeyValue(key: "filter.lfs.clean", value: "git-lfs clean -- %f")]
        let global = try HostGitReadRepository.globalText(carried: [], userDrivers: drivers, lfsFilter: lfs, exemptEntries: e7)
        #expect(global.contains("[merge \"ours\"]\n\tdriver = \"true\"\n"))
        for key in ["core.fsmonitor", "diff.x.textconv", "hook.x.command", "filter.plain"] {
            #expect(throws: HostGitProfileFailure.unwritableEntry, "\(key) as a driver") {
                try HostGitReadRepository.globalText(
                    carried: [], userDrivers: [HostGitKeyValue(key: key, value: "m")], lfsFilter: [], exemptEntries: [])
            }
        }
        #expect(throws: HostGitProfileFailure.unwritableEntry) {
            try HostGitReadRepository.globalText(
                carried: [], userDrivers: [], lfsFilter: [HostGitKeyValue(key: "filter.crypt.clean", value: "c")],
                exemptEntries: [])
        }
    }

    @Test func worktreeConfigNeverEnabled() throws {
        #expect(throws: HostGitProfileFailure.unwritableEntry) {
            try HostGitReadRepository.configText(
                carried: [HostGitKeyValue(key: "extensions.worktreeConfig", value: "true")], exemptEntries: [], isBare: false,
                includesWorktreeKeys: true)
        }
        #expect(throws: HostGitProfileFailure.unwritableEntry) {
            try HostGitReadRepository.configText(
                carried: [HostGitKeyValue(key: "include.path", value: "elsewhere")], exemptEntries: [], isBare: false,
                includesWorktreeKeys: false)
        }
        // The include is written by the flag only, last, and names only the app's own file.
        let text = try HostGitReadRepository.configText(
            carried: [HostGitKeyValue(key: "user.name", value: "n")], exemptEntries: [], isBare: false, includesWorktreeKeys: true)
        #expect(!text.lowercased().contains("worktreeconfig"))
        #expect(text.hasSuffix("[include]\n\tpath = \"config.worktree-carried\"\n"))
    }

    /// Fix of review 5, S2's first line: the guard lets through only the extensions 3.12.2 carries, whatever the lists
    /// say, so no text function can write `extensions.worktreeConfig` or any other extension into a profile file.
    @Test func guardWritesOnlyTheCarriedExtensions() throws {
        let refused = ["extensions.worktreeConfig", "extensions.submodulePathConfig", "extensions.objectStorage",
                       "extensions.r1futureextension", "extensions.x.objectformat", "extensions..noop"]
        for key in refused {
            let entry = [HostGitKeyValue(key: key, value: "true")]
            #expect(throws: HostGitProfileFailure.unwritableEntry, "\(key)") {
                try HostGitReadRepository.configText(carried: entry, exemptEntries: [], isBare: false, includesWorktreeKeys: false)
            }
            #expect(throws: HostGitProfileFailure.unwritableEntry, "\(key)") {
                try HostGitReadRepository.worktreeKeysText(entry)
            }
            #expect(throws: HostGitProfileFailure.unwritableEntry, "\(key)") {
                try HostGitReadRepository.globalText(carried: entry, userDrivers: [], lfsFilter: [], exemptEntries: [])
            }
        }
        let carried = [
            HostGitKeyValue(key: "core.repositoryformatversion", value: "1"),
            HostGitKeyValue(key: "extensions.objectformat", value: "sha256"),
            HostGitKeyValue(key: "extensions.compatObjectFormat", value: "sha1"),
            HostGitKeyValue(key: "extensions.refStorage", value: "reftable"),
            HostGitKeyValue(key: "extensions.partialClone", value: "origin"),
            HostGitKeyValue(key: "extensions.preciousObjects", value: "true"),
            HostGitKeyValue(key: "extensions.relativeWorktrees", value: "true"),
            HostGitKeyValue(key: "extensions.noop", value: "true"),
        ]
        let text = try HostGitReadRepository.configText(
            carried: carried, exemptEntries: [], isBare: false, includesWorktreeKeys: false)
        #expect(try listedBack(text).count == carried.count + 1)
    }

    /// Fix of review 5, N2, M1 and of review 4, SF1, as the guard's second line behind the lists: the file keys git dies
    /// on or copies hooks from, the index-reading keys and the autostash switches are never written as carried entries.
    @Test func guardRefusesFileIndexAndAutostashKeys() throws {
        let refused = ["init.templateDir", "mailmap.file", "blame.ignoreRevsFile", "diff.orderFile", "fetch.fsck.skipList",
                       "fetch.FSCK.skipList", "fsck.skipList", "index.threads", "index.recordOffsetTable",
                       "index.recordEndOfIndexEntries", "rebase.autoStash", "merge.autoStash", "pull.autoStash"]
        for key in refused {
            let entry = [HostGitKeyValue(key: key, value: "x")]
            #expect(throws: HostGitProfileFailure.unwritableEntry, "\(key)") {
                try HostGitReadRepository.configText(carried: entry, exemptEntries: [], isBare: false, includesWorktreeKeys: false)
            }
            #expect(throws: HostGitProfileFailure.unwritableEntry, "\(key)") {
                try HostGitReadRepository.globalText(carried: entry, userDrivers: [], lfsFilter: [], exemptEntries: [])
            }
        }
        // Their data neighbours stay writable.
        let kept = ["index.version", "index.skipHash", "rebase.autoSquash", "fetch.fsck.missingEmail", "diff.algorithm",
                    "merge.ff", "pull.rebase"].map { HostGitKeyValue(key: $0, value: "x") }
        _ = try HostGitReadRepository.configText(carried: kept, exemptEntries: [], isBare: false, includesWorktreeKeys: false)
    }

    /// Fix of delta review 5, MF2, in the guard: a carried key whose value git takes as more than a name is never written,
    /// in any profile file. git 2.56.1 keeps every ref at the path of a `<format>://<path>` `refStorage` and compares the
    /// format name with `strcmp`; it passes a promisor remote's name to `fetch` as an argument.
    @Test func guardRefusesValuesGitTakesAsMoreThanAName() throws {
        let refused: [HostGitKeyValue] = [
            HostGitKeyValue(key: "extensions.refStorage", value: "files:///elsewhere/.git"),
            HostGitKeyValue(key: "extensions.refStorage", value: "reftable:///elsewhere/.git"),
            HostGitKeyValue(key: "extensions.refStorage", value: "files://relative"),
            HostGitKeyValue(key: "extensions.refStorage", value: "files://"),
            HostGitKeyValue(key: "extensions.refStorage", value: "FILES"),
            HostGitKeyValue(key: "extensions.refStorage", value: "Reftable"),
            HostGitKeyValue(key: "extensions.refStorage", value: "files "),
            HostGitKeyValue(key: "extensions.refStorage", value: ""),
            HostGitKeyValue(key: "extensions.refStorage", value: nil),
            HostGitKeyValue(key: "extensions.partialClone", value: "--upload-pack=x"),
            HostGitKeyValue(key: "extensions.partialClone", value: "-x"),
            HostGitKeyValue(key: "extensions.partialClone", value: nil),
            HostGitKeyValue(key: "remote.--upload-pack=x.promisor", value: "true"),
            HostGitKeyValue(key: "remote.-x.partialCloneFilter", value: "blob:none"),
        ]
        for (index, entry) in refused.enumerated() {
            let label = "refused entry \(index)"
            #expect(throws: HostGitProfileFailure.unwritableEntry, "\(label)") {
                try HostGitReadRepository.configText(carried: [entry], exemptEntries: [], isBare: false, includesWorktreeKeys: false)
            }
            #expect(throws: HostGitProfileFailure.unwritableEntry, "\(label)") {
                try HostGitReadRepository.worktreeKeysText([entry])
            }
            #expect(throws: HostGitProfileFailure.unwritableEntry, "\(label)") {
                try HostGitReadRepository.globalText(carried: [entry], userDrivers: [], lfsFilter: [], exemptEntries: [])
            }
        }
        // The plain names, an ordinary promisor and its neighbours stay writable.
        let kept: [HostGitKeyValue] = [
            HostGitKeyValue(key: "extensions.refStorage", value: "files"),
            HostGitKeyValue(key: "extensions.refStorage", value: "reftable"),
            HostGitKeyValue(key: "extensions.partialClone", value: "origin"),
            HostGitKeyValue(key: "remote.origin.promisor", value: "true"),
            HostGitKeyValue(key: "remote.origin.partialCloneFilter", value: "blob:none"),
            HostGitKeyValue(key: "remote.-x.url", value: "https://example.invalid/x.git"),
        ]
        let text = try HostGitReadRepository.configText(
            carried: kept, exemptEntries: [], isBare: false, includesWorktreeKeys: false)
        #expect(try listedBack(text).count == kept.count + 1)
    }

    @Test func markersNotWrittenIntoProfileConfig() {
        // Row g of 3.6.1 passes `-c filter.<d>.required=true` to staging verbs only (H3-D75); no `filter.*` key can be
        // written into `S/config` or the included file, whatever the caller passes.
        for key in ["filter.crypt.required", "filter.lfs.required", "filter.crypt.clean"] {
            #expect(throws: HostGitProfileFailure.unwritableEntry) {
                try HostGitReadRepository.configText(
                    carried: [HostGitKeyValue(key: key, value: "true")], exemptEntries: [], isBare: false,
                    includesWorktreeKeys: false)
            }
            #expect(throws: HostGitProfileFailure.unwritableEntry) {
                try HostGitReadRepository.worktreeKeysText([HostGitKeyValue(key: key, value: "true")])
            }
        }
    }

    @Test func unwritableEntriesRefused() {
        let refused: [HostGitKeyValue] = [
            HostGitKeyValue(key: "user.name", value: "nul\u{0}inside"),
            HostGitKeyValue(key: "branch.new\nline.remote", value: "origin"),
            HostGitKeyValue(key: "branch.nul\u{0}x.remote", value: "origin"),
            HostGitKeyValue(key: "user.9name", value: "x"),
            HostGitKeyValue(key: "user.na_me", value: "x"),
            HostGitKeyValue(key: "us er.name", value: "x"),
            HostGitKeyValue(key: "nodot", value: "x"),
        ]
        for entry in refused {
            #expect(throws: HostGitProfileFailure.unwritableEntry, "\(entry.key)") {
                try HostGitReadRepository.configText(carried: [entry], exemptEntries: [], isBare: false, includesWorktreeKeys: false)
            }
            #expect(throws: HostGitProfileFailure.unwritableEntry, "\(entry.key)") {
                try HostGitReadRepository.globalText(carried: [entry], userDrivers: [], lfsFilter: [], exemptEntries: [])
            }
        }
    }

    @Test func repositoryLockIsExclusivePerHashAndRethrows() async throws {
        let lock = HostGitRepositoryLock.forRepository(hash: "r1-test-\(UUID().uuidString)")
        let other = HostGitRepositoryLock.forRepository(hash: "r1-test-\(UUID().uuidString)")
        let occupancy = ReadRepositoryOccupancy()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    await lock.withLock {
                        await occupancy.enter()
                        for _ in 0..<5 { await Task.yield() }
                        await occupancy.leave()
                    }
                }
            }
        }
        #expect(await occupancy.highest == 1)
        // Another hash never waits on this one.
        let inner = await lock.withLock { await other.withLock { 7 } }
        #expect(inner == 7)
        // A throwing body releases the lock.
        struct Marker: Error {}
        await #expect(throws: Marker.self) {
            try await lock.withLock { () async throws -> Void in throw Marker() }
        }
        #expect(await lock.withLock { true })
    }

    @Test func repositoryLockIsOnePerHash() {
        let hash = "r1-same-\(UUID().uuidString)"
        #expect(HostGitRepositoryLock.forRepository(hash: hash) === HostGitRepositoryLock.forRepository(hash: hash))
        #expect(HostGitRepositoryLock.forRepository(hash: hash) !== HostGitRepositoryLock.forRepository(hash: hash + "x"))
    }

    #if !os(Windows)
    @Test func valueWithNewlineCannotInjectKey() throws {
        let hostile = "x\n[core]\n\tfsmonitor = /tmp/marker\n[hook \"a\"]\n\tcommand = /tmp/marker"
        let carried = [HostGitKeyValue(key: "user.name", value: hostile)]
        let text = try HostGitReadRepository.configText(
            carried: carried, exemptEntries: [], isBare: false, includesWorktreeKeys: false)
        let listed = try listedBack(text)
        #expect(listed == [HostGitKeyValue(key: "core.bare", value: "false"), HostGitKeyValue(key: "user.name", value: hostile)])
        #expect(!keys(listed).contains("core.fsmonitor"))
        #expect(!keys(listed).contains("hook.a.command"))
    }

    @Test func subsectionWithQuoteRoundTrips() throws {
        let subsections = ["we\"ird", "back\\slash", "close]bracket", "with/slash", "with space", "caf\u{E9}", "", "a.b.c"]
        let carried = subsections.map { HostGitKeyValue(key: "branch.\($0).remote", value: "origin") }
        let text = try HostGitReadRepository.configText(
            carried: carried, exemptEntries: [], isBare: false, includesWorktreeKeys: false)
        let intended = [HostGitKeyValue(key: "core.bare", value: "false")] + carried
        let listed = try listedBack(text)
        #expect(HostGitReadRepository.readBackMatches(listing: listed, intended: intended), "\(listed)")
    }

    @Test func builtConfigRoundTripsExactly() throws {
        let values = [
            "quote\"inside", "back\\slash", "new\nline", "tab\there", "back\u{8}space", "semi;colon", "hash#mark",
            "  leading and trailing  ", "lone\rcr", "crlf\r\nend", "\u{65E5}\u{672C}\u{8A9E} caf\u{E9}", "",
        ]
        let carried = values.enumerated().map { HostGitKeyValue(key: "remote.r\($0.offset).url", value: $0.element) }
            + [HostGitKeyValue(key: "rerere.enabled", value: nil)]
        let config = try HostGitReadRepository.configText(
            carried: carried, exemptEntries: [], isBare: false, includesWorktreeKeys: true)
        let intended = [HostGitKeyValue(key: "core.bare", value: "false")] + carried
            + [HostGitKeyValue(key: "include.path", value: HostGitReadRepository.worktreeKeysFileName)]
        let listedConfig = try listedBack(config)
        #expect(HostGitReadRepository.readBackMatches(listing: listedConfig, intended: intended), "\(listedConfig)")
        let worktree = try HostGitReadRepository.worktreeKeysText(carried)
        let listedWorktree = try listedBack(worktree)
        #expect(HostGitReadRepository.readBackMatches(listing: listedWorktree, intended: carried))
        let driver = HostGitKeyValue(key: "merge.ours.driver", value: "true")
        let global = try HostGitReadRepository.globalText(
            carried: carried, userDrivers: [driver], lfsFilter: [], exemptEntries: [])
        let listedGlobal = try listedBack(global)
        #expect(HostGitReadRepository.readBackMatches(listing: listedGlobal, intended: carried + [driver]))
    }

    @Test func valuelessEntryWrittenAsBareName() throws {
        let carried = [HostGitKeyValue(key: "rerere.enabled", value: nil), HostGitKeyValue(key: "core.autocrlf", value: nil),
                       HostGitKeyValue(key: "user.name", value: "")]
        let text = try HostGitReadRepository.configText(
            carried: carried, exemptEntries: [], isBare: false, includesWorktreeKeys: false)
        #expect(text.contains("[rerere]\n\tenabled\n"))
        #expect(text.contains("[core]\n\tautocrlf\n"))
        #expect(text.contains("[user]\n\tname = \"\"\n"))
        let listed = try listedBack(text)
        #expect(listed == [HostGitKeyValue(key: "core.bare", value: "false")] + carried)
        // git reads the bare name as true.
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        try sandbox.write(sandbox.root + "/c", text)
        let enabled = try sandbox.git(["config", "--file", sandbox.root + "/c", "--type=bool", "rerere.enabled"], in: sandbox.root)
        #expect(enabled.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true")
    }
    #endif
}

// MARK: - Suite 2: the builder, the no-location file and the launch sweep (reaches parts A, B, C and R6)

#if !os(Windows)
@Suite("Host git app-owned profile: builder")
struct HostGitReadRepositoryBuilderTests {
    private static func profilePath(_ location: HostGitLocation, admin: String?, _ sandbox: ReadRepositorySandbox) -> String {
        HostGitProfile.profileDirectory(
            commonDirectory: location.commonDirectory, adminDirectoryName: admin, dataRoot: sandbox.dataRoot)
    }

    // MARK: The guarantee against program keys

    @Test func builtConfigNeverCarriesFsmonitorOrAnyRepositoryProgramKey() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let workTree = try #require(main.workTree)
        let hooks = sandbox.root + "/hooks"
        try FileManager.default.createDirectory(atPath: hooks, withIntermediateDirectories: true)
        let preCommit = try sandbox.marker("pre-commit")
        try FileManager.default.copyItem(atPath: preCommit, toPath: hooks + "/pre-commit")
        let hostile: [(String, String)] = try [
            ("core.fsmonitor", sandbox.marker("fsmonitor")), ("core.hooksPath", hooks),
            ("filter.evil.clean", sandbox.marker("clean")), ("diff.evil.textconv", sandbox.marker("textconv")),
            ("core.sshCommand", sandbox.marker("ssh")), ("credential.helper", sandbox.marker("helper")),
            ("user.name", "Test"), ("user.email", "test@example.invalid"),
        ]
        for (key, value) in hostile {
            try sandbox.git(["config", key, value], in: workTree)
        }
        try sandbox.write(workTree + "/.gitattributes", "* filter=evil diff=evil\n")
        try sandbox.write(workTree + "/a.txt", "changed\n")

        let profile = try await sandbox.readLocation(main, trust: sandbox.trust(recorded: [main.commonDirectory])).get()
        let forbidden = ["core.fsmonitor", "core.hookspath", "filter.evil.clean", "diff.evil.textconv", "core.sshcommand",
                         "credential.helper"]
        let files = [profile.commonDirectory + "/config", profile.globalConfigPath,
                     profile.commonDirectory + "/" + HostGitReadRepository.worktreeKeysFileName]
        for file in files where FileManager.default.fileExists(atPath: file) {
            let listed = try keys(sandbox.listing(file)).map { $0.lowercased() }
            for key in forbidden {
                #expect(!listed.contains(key), "\(key) written into \(file)")
            }
            let text = sandbox.read(file) ?? ""
            #expect(!text.contains(sandbox.root + "/bin"), "a marker program named in \(file)")
            #expect(!text.contains(hooks), "the hooks folder named in \(file)")
        }
        // The repository's filter is a required marker for the runner, never a definition (H3-D75).
        #expect(profile.requiredFilters == ["evil"])

        // Through the profile git runs none of them, `commit` included (the fsmonitor finding on 2.47.3: only the key's
        // absence from what git reads protects a commit).
        sandbox.clearMarkers()
        for call in [["status", "--porcelain"], ["diff", "HEAD", "--", "a.txt"],
                     ["commit", "-q", "--allow-empty", "-m", "profiled"]] {
            let result = try sandbox.profiled(call, location: main, profile: profile)
            #expect(result.status == 0, "\(call): \(result.stderr)")
        }
        #expect(sandbox.markerWords().isEmpty, "ran: \(sandbox.markerWords())")

        // Control: the plain location runs them.
        _ = try runReadRepositoryGit(["status", "--porcelain"], cwd: workTree, environment: sandbox.environment)
        #expect(!sandbox.markerWords().isEmpty)
    }

    @Test func carriedAndNeverCarriedAreDisjoint() throws {
        let url = try #require(
            Bundle.module.url(forResource: "git-config-keys", withExtension: "txt", subdirectory: "Fixtures"))
        let documented = try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        #expect(documented.count > 500)
        let literals = (HostGitProfileKeys.carried + HostGitProfileKeys.neverCarried).filter { !$0.contains("*") }
        // The one overlap the constant's comment names (3.12.2): a file under the carried `fetch.fsck.*`.
        let named: Set<String> = ["fetch.fsck.skiplist"]
        var overlaps = Set<String>()
        for key in documented + literals {
            let carried = HostGitProfileKeys.carried.contains {
                HostGitProfileKeys.matches($0, key: key, caseInsensitiveSubsection: false)
            }
            let never = HostGitProfileKeys.neverCarried.contains {
                HostGitProfileKeys.matches($0, key: key, caseInsensitiveSubsection: true)
            }
            if carried && never { overlaps.insert(key.lowercased()) }
        }
        #expect(overlaps.subtracting(named).isEmpty, "matched by both lists: \(overlaps.subtracting(named).sorted())")
        for key in named {
            #expect(!HostGitProfileKeys.isCarried(key), "\(key): neverCarried must win")
        }
        // The exempt keys are never carried outside the exemption. Round 6g (class T, H3-D145): a literal exempt-only key
        // is either never carried, or carried only from the user's files (`lfs.pushurl`, as `http.**` and `remote.*.pushurl`).
        for key in HostGitProfileKeys.exemptOnly where !key.contains("*") {
            let userFilesOnly = HostGitProfileKeys.userFilesOnly.contains {
                HostGitProfileKeys.matches($0, key: key, caseInsensitiveSubsection: true)
            }
            #expect(!HostGitProfileKeys.isCarried(key) || userFilesOnly, "\(key)")
        }
    }

    // MARK: Layout

    @Test func profilePerGitDirectoryNamesAndLinks() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let a = try sandbox.worktree(of: main, at: "wt-a", branch: "a")
        let named = try sandbox.worktree(of: main, at: "x/main", branch: "m2")
        #expect(lastComponent(named.gitDirectory) == "main")
        try sandbox.git(["config", "extensions.worktreeConfig", "true"], in: main.workTree!)
        try sandbox.git(["config", "--worktree", "user.name", "MainName"], in: main.workTree!)
        try sandbox.git(["config", "--worktree", "user.name", "AName"], in: a.workTree!)
        try sandbox.git(["config", "--worktree", "user.name", "NamedMain"], in: named.workTree!)
        let trust = sandbox.trust(recorded: [main.commonDirectory])

        var paths: [String] = []
        for (location, admin, name) in [(main, nil as String?, "MainName"), (a, "wt-a", "AName"), (named, "main", "NamedMain")] {
            let profile = try await sandbox.readLocation(location, trust: trust).get()
            #expect(profile.commonDirectory == Self.profilePath(location, admin: admin, sandbox))
            paths.append(profile.commonDirectory)
            for link in ["HEAD", "objects", "refs", "packed-refs", "reftable", "worktrees", "rr-cache", "lfs", "shallow"] {
                #expect(sandbox.linkTarget(profile.commonDirectory + "/" + link) == main.commonDirectory + "/" + link)
            }
            let carried = try sandbox.listing(profile.commonDirectory + "/" + HostGitReadRepository.worktreeKeysFileName)
            #expect(value("user.name", in: carried) == (name))
            let read = try sandbox.profiled(["config", "user.name"], location: location, profile: profile)
            #expect(read.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == name)
        }
        #expect(Set(paths).count == 3)
        #expect(lastComponent(paths[0]) == "main")
        #expect(paths[2] != paths[0], "an admin directory named main must not collide with the main checkout")

        // A pointer whose spelling differs in case from the listed name (a case-insensitive volume only): one `S`, not
        // rebuilt at every call, not swept.
        let worktreesFolder = main.commonDirectory + "/worktrees"
        let upper = worktreesFolder + "/WT-A"
        if FileManager.default.fileExists(atPath: upper) && !sandbox.entryNames(worktreesFolder).contains("WT-A") {
            try sandbox.write(a.workTree! + "/.git", "gitdir: \(upper)\n")
            // The location as the app gets it: from the resolver, which names it in the file system's own spelling (round
            // 5b, delta review 2 S2), so the builder never sees `WT-A` (a hand-made `WT-A` location has no identity and
            // fails the build: integration round 4a, E3).
            let spelled = try HostGitLocationResolver.checkWorkTree(a.workTree!, trust: trust).get()
            #expect(spelled.gitDirectory == a.gitDirectory)
            let listedProfile = paths[1]
            let capture = HostGitLogCapture()
            try await HostGitNotices.$testCapture.withValue(capture) {
                for _ in 0..<3 {
                    let profile = try await sandbox.readLocation(spelled, trust: trust).get()
                    #expect(profile.commonDirectory == listedProfile)
                }
                try sandbox.git(["config", "core.autocrlf", "false"], in: main.workTree!)
                _ = try await sandbox.readLocation(main, trust: trust).get()
            }
            #expect(!profileLines(capture).contains { $0.contains("event=built") })
            #expect(FileManager.default.fileExists(atPath: listedProfile + "/config"), "the live S was swept")
        } else {
            print("profilePerGitDirectoryNamesAndLinks: case-differing pointer skipped on a case-sensitive volume")
        }
    }

    @Test func headIsALinkToTheRealHead() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let wt = try sandbox.worktree(of: main, at: "wt", branch: "side")
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        let profile = try await sandbox.readLocation(main, trust: trust).get()
        #expect(sandbox.linkTarget(profile.commonDirectory + "/HEAD") == main.commonDirectory + "/HEAD")
        let head = try sandbox.profiled(["symbolic-ref", "HEAD"], location: main, profile: profile)
        #expect(head.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "refs/heads/main")
        // From the linked worktree, git's guard still sees the main checkout's branch through the link.
        let wtProfile = try await sandbox.readLocation(wt, trust: trust).get()
        let checkout = try sandbox.profiled(["checkout", "-q", "main"], location: wt, profile: wtProfile)
        #expect(checkout.status != 0)
    }

    @Test func shallowLinkedIntoReadDirectory() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let profile = try await sandbox.readLocation(main, trust: sandbox.trust(recorded: [main.commonDirectory])).get()
        // Dangling while the repository is not shallow.
        #expect(sandbox.linkTarget(profile.commonDirectory + "/shallow") == main.commonDirectory + "/shallow")
        #expect(!FileManager.default.fileExists(atPath: profile.commonDirectory + "/shallow"))
        let shallow = try sandbox.profiled(["rev-parse", "--is-shallow-repository"], location: main, profile: profile)
        #expect(shallow.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "false")
    }

    @Test func lfsLinkedIntoReadDirectory() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let profile = try await sandbox.readLocation(main, trust: sandbox.trust(recorded: [main.commonDirectory])).get()
        #expect(sandbox.linkTarget(profile.commonDirectory + "/lfs") == main.commonDirectory + "/lfs")
        try FileManager.default.createDirectory(
            atPath: main.commonDirectory + "/lfs/objects", withIntermediateDirectories: true)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: profile.commonDirectory + "/lfs/objects", isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
    }

    @Test func remoteUrlKeysCopiedAsDataOnly() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let workTree = try #require(main.workTree)
        let settings: [(String, String)] = try [
            ("remote.origin.url", "https://example.invalid/r.git"), ("remote.origin.pushurl", "ssh://git@example.invalid/r.git"),
            ("remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"),
            ("remote.origin.lfsurl", "https://lfs.example.invalid/r"), ("lfs.url", "https://lfs.example.invalid/all"),
            ("url.https://mirror.invalid/.insteadOf", "https://example.invalid/"),
            ("remote.origin.uploadpack", sandbox.marker("uploadpack")),
            ("remote.origin.receivepack", sandbox.marker("receivepack")),
            ("remote.origin.proxy", "http://proxy.invalid:3128"), ("http.proxy", "http://proxy.invalid:3128"),
        ]
        for (key, value) in settings {
            try sandbox.git(["config", key, value], in: workTree)
        }
        // Round 6f (class T, h3-6f-plan RC-2 (b), H3-D132): `remote.*.pushurl`, `url.*.insteadOf` and
        // `url.*.pushInsteadOf` are carried from the repository only for an exempt location. A location that is not
        // exempt keeps every other remote key as data, and git there pushes to the URL it was given, unrewritten.
        let profile = try await sandbox.readLocation(main, trust: sandbox.trust(recorded: [main.commonDirectory])).get()
        let listed = try sandbox.listing(profile.commonDirectory + "/config")
        // Landing 1b, class P (pre-approved shape): old "a location that is not exempt keeps the repository's remote.<n>.url,
        // .fetch, .lfsurl and lfs.url as data"; new "it does not (the origin pin: where a call goes is the app's, not the
        // repository's); the exempt half below is unchanged".
        #expect(value("remote.origin.url", in: listed) == nil)
        #expect(value("remote.origin.fetch", in: listed) == nil)
        #expect(value("remote.origin.lfsurl", in: listed) == nil)
        #expect(value("lfs.url", in: listed) == nil)
        for key in [
            "remote.origin.uploadpack", "remote.origin.receivepack", "remote.origin.proxy", "http.proxy",
            "remote.origin.pushurl", "url.https://mirror.invalid/.insteadof",
        ] {
            #expect(value(key, in: listed) == nil, "\(key)")
        }
        // Landing 1b, class P (same shape): git there finds no remote of the repository at all.
        let url = try sandbox.profiled(["remote", "get-url", "origin"], location: main, profile: profile)
        #expect(url.status != 0 && url.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        // The same repository exempt (section 3.6.6): its own push URL and rewrite are carried as data, as before.
        let exemptTrust = sandbox.trust(recorded: [main.commonDirectory], exempt: [main.commonDirectory])
        let exempt = try await sandbox.readLocation(main, trust: exemptTrust, keeps: true).get()
        let exemptListed = try sandbox.listing(exempt.commonDirectory + "/config")
        #expect(value("remote.origin.url", in: exemptListed) == ("https://example.invalid/r.git"))
        #expect(value("remote.origin.pushurl", in: exemptListed) == ("ssh://git@example.invalid/r.git"))
        #expect(value("url.https://mirror.invalid/.insteadof", in: exemptListed) == ("https://example.invalid/"))
        for key in ["remote.origin.uploadpack", "remote.origin.receivepack"] {
            #expect(value(key, in: exemptListed) == nil, "\(key)")
        }
        let exemptURL = try sandbox.profiled(["remote", "get-url", "origin"], location: main, profile: exempt)
        #expect(exemptURL.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "https://mirror.invalid/r.git")
    }

    @Test func worktreeConfigCarriedOnlyWithTheExtension() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let wt = try sandbox.worktree(of: main, at: "wt", branch: "side")
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        try sandbox.write(wt.gitDirectory + "/config.worktree", "[user]\n\tname = WorktreeOnly\n")
        let without = try await sandbox.readLocation(wt, trust: trust).get()
        #expect(!FileManager.default.fileExists(
            atPath: without.commonDirectory + "/" + HostGitReadRepository.worktreeKeysFileName))
        let plain = try sandbox.listing(without.commonDirectory + "/config")
        #expect(value("include.path", in: plain) == nil)
        #expect(value("user.name", in: plain) == nil)

        try sandbox.git(["config", "extensions.worktreeConfig", "true"], in: main.workTree!)
        let with = try await sandbox.readLocation(wt, trust: trust).get()
        #expect(with.commonDirectory == without.commonDirectory)
        let carried = try sandbox.listing(with.commonDirectory + "/" + HostGitReadRepository.worktreeKeysFileName)
        #expect(value("user.name", in: carried) == ("WorktreeOnly"))
        let config = try sandbox.listing(with.commonDirectory + "/config")
        #expect(config.last == HostGitKeyValue(key: "include.path", value: HostGitReadRepository.worktreeKeysFileName))
        #expect(!keys(config).contains("extensions.worktreeconfig"))
        let read = try sandbox.profiled(["config", "user.name"], location: wt, profile: with)
        #expect(read.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "WorktreeOnly")
    }

    // MARK: Lifecycle

    @Test func recreatedAdminDirectoryRebuildsItsProfile() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let wt = try sandbox.worktree(of: main, at: "wt", branch: "side")
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        let first = try await sandbox.readLocation(wt, trust: trust).get()
        // The old admin directory is kept elsewhere so the new one cannot reuse its inode.
        try FileManager.default.moveItem(atPath: wt.gitDirectory, toPath: sandbox.root + "/old-admin")
        try FileManager.default.removeItem(atPath: wt.workTree!)
        try sandbox.git(["worktree", "add", "-q", wt.workTree!, "side"], in: main.workTree!)
        let capture = HostGitLogCapture()
        let second = try await HostGitNotices.$testCapture.withValue(capture) {
            try await sandbox.readLocation(wt, trust: trust).get()
        }
        #expect(second.commonDirectory == first.commonDirectory)
        #expect(capture.lines.contains { $0.line.contains("event=refreshed") || $0.line.contains("event=built") })
    }

    @Test func sweepRemovesProfilesOfVanishedWorktrees() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let wt = try sandbox.worktree(of: main, at: "wt", branch: "side")
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        let mainProfile = try await sandbox.readLocation(main, trust: trust).get()
        let wtProfile = try await sandbox.readLocation(wt, trust: trust).get()
        #expect(FileManager.default.fileExists(atPath: wtProfile.commonDirectory))
        try sandbox.git(["worktree", "remove", "--force", wt.workTree!], in: main.workTree!)
        // A stamp change makes the next call refresh, and every refresh sweeps.
        try sandbox.git(["config", "core.autocrlf", "false"], in: main.workTree!)
        _ = try await sandbox.readLocation(main, trust: trust).get()
        #expect(!FileManager.default.fileExists(atPath: wtProfile.commonDirectory))
        #expect(FileManager.default.fileExists(atPath: mainProfile.commonDirectory + "/config"))
    }

    @Test func refreshedOnlyWhenStampsChange() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        let capture = HostGitLogCapture()
        try await HostGitNotices.$testCapture.withValue(capture) {
            let profile = try await sandbox.readLocation(main, trust: trust).get()
            let config = profile.commonDirectory + "/config"
            let inode = sandbox.inode(config)
            #expect(profileLines(capture).count == 1)
            #expect(profileLines(capture).first?.contains("event=built") == true)

            _ = try await sandbox.readLocation(main, trust: trust).get()
            #expect(profileLines(capture).count == 1, "a fresh S was rebuilt or refreshed: \(profileLines(capture))")
            #expect(sandbox.inode(config) == inode)

            try sandbox.write(main.workTree! + "/a.txt", "work-tree change only\n")
            _ = try await sandbox.readLocation(main, trust: trust).get()
            #expect(profileLines(capture).count == 1)

            try sandbox.git(["config", "core.autocrlf", "false"], in: main.workTree!)
            _ = try await sandbox.readLocation(main, trust: trust).get()
            #expect(profileLines(capture).count == 2)
            #expect(profileLines(capture).last?.contains("event=refreshed") == true)
            let listed = try sandbox.listing(config)
            #expect(value("core.autocrlf", in: listed) == "false")
            #expect(sandbox.inode(config) != inode)
        }
    }

    @Test func refreshNeverReplacesConfigUnderARunningWrite() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        let profile = try await sandbox.readLocation(main, trust: trust).get()
        let config = profile.commonDirectory + "/config"
        let before = sandbox.read(config)

        // A config-writing call holds the repository's lock: the refresh waits for it.
        try sandbox.git(["config", "user.name", "Changed"], in: main.workTree!)
        let lock = HostGitRepositoryLock.forRepository(hash: HostGitProfile.repositoryKey(commonDirectory: main.commonDirectory))
        let waiting = await lock.withLock {
            () async -> Task<Result<HostGitReadLocation, HostGitProfileFailure>, Never> in
            let task = Task { await sandbox.readLocation(main, trust: trust) }
            for _ in 0..<200 { await Task.yield() }
            #expect(sandbox.read(config) == before, "S/config was replaced while the lock was held")
            return task
        }
        _ = try await waiting.value.get()
        let refreshed = try sandbox.listing(config)
        #expect(value("user.name", in: refreshed) == "Changed")

        // git itself holding `S/config.lock`: the refresh never replaces the file under it.
        let held = sandbox.read(config)
        try sandbox.write(config + ".lock", "")
        try sandbox.git(["config", "user.name", "Again"], in: main.workTree!)
        let refused = await sandbox.readLocation(main, trust: trust)
        #expect(refused == .failure(.buildFailed))
        #expect(sandbox.read(config) == held)
        #expect(FileManager.default.fileExists(atPath: config + ".lock"))
    }

    @Test func concurrentBuildsYieldOneDirectory() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        let capture = HostGitLogCapture()
        let results = await HostGitNotices.$testCapture.withValue(capture) {
            await withTaskGroup(of: Result<HostGitReadLocation, HostGitProfileFailure>.self) { group in
                for _ in 0..<8 {
                    group.addTask { await sandbox.readLocation(main, trust: trust) }
                }
                var all: [Result<HostGitReadLocation, HostGitProfileFailure>] = []
                for await result in group { all.append(result) }
                return all
            }
        }
        let paths = try Set(results.map { try $0.get().commonDirectory })
        #expect(paths.count == 1)
        #expect(capture.lines.filter { $0.line.contains("event=built") }.count == 1)
        let built = try #require(paths.first)
        // `.lock`: the cross-process lock file the slow path takes (round 4a).
        #expect(sandbox.entryNames(parentPath(built)) == [".lock", "main"])
    }

    @Test func twoProcessesBuildingOneProfileShareIt() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        let target = Self.profilePath(main, admin: nil, sandbox)
        let base = sandbox.probe
        let once = ReadRepositoryOnce()
        // The other process's builder: at this builder's first read-back, a complete `S` appears at the name (copied,
        // links as links, from this builder's sibling), as if another app instance had renamed its own first.
        let racing: @Sendable ([String], String) async throws -> String = { arguments, cwd in
            if let file = arguments.first(where: { $0.contains("/.build-") }), once.claim() {
                let sibling = parentPath(file)
                let copy = Process()
                copy.executableURL = URL(fileURLWithPath: "/bin/cp")
                copy.arguments = ["-RP", sibling, target]
                try copy.run()
                copy.waitUntilExit()
            }
            return try await base(arguments, cwd)
        }
        let capture = HostGitLogCapture()
        let profile = try await HostGitNotices.$testCapture.withValue(capture) {
            try await sandbox.readLocation(main, trust: trust, probe: racing).get()
        }
        #expect(profile.commonDirectory == target)
        #expect(capture.lines.contains { $0.line.contains("event=joined") })
        #expect(sandbox.entryNames(parentPath(target)) == [".lock", "main"])
        #expect(sandbox.linkTarget(target + "/HEAD") == main.commonDirectory + "/HEAD")
    }

    /// The SDK's fix note, I1, in the app's builder: plain `git worktree prune` removes an emptied `<C>/worktrees` while
    /// `S` stays fresh. The next call still takes the fast path (nothing logged) and leaves a real folder behind
    /// `S/worktrees`, so a profiled `worktree add` works. A link planted at that name is refused (step 5a), never followed.
    @Test func worktreesFolderEnsuredOnTheFastPath() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        let worktrees = main.commonDirectory + "/worktrees"
        _ = try await sandbox.readLocation(main, trust: trust).get()
        #expect(isRealDirectory(worktrees))
        try FileManager.default.removeItem(atPath: worktrees)

        let capture = HostGitLogCapture()
        let profile = try await HostGitNotices.$testCapture.withValue(capture) {
            try await sandbox.readLocation(main, trust: trust).get()
        }
        #expect(profileLines(capture).isEmpty, "the fresh S was rebuilt or refreshed")
        #expect(isRealDirectory(worktrees), "the fast path left S/worktrees dangling")
        let add = try sandbox.profiled(
            ["worktree", "add", "-q", "--no-checkout", "-b", "side", sandbox.agent + "/wt"], location: main, profile: profile)
        #expect(add.status == 0, "a profiled worktree add failed")

        // A link planted at the name: refused, and nothing is created through it.
        try FileManager.default.removeItem(atPath: worktrees)
        let elsewhere = sandbox.root + "/worktrees-elsewhere"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: worktrees, withDestinationPath: elsewhere)
        let refused = await sandbox.readLocation(main, trust: trust)
        #expect(refused == .failure(.buildFailed))
        #expect(sandbox.entryNames(elsewhere).isEmpty)
        #expect(sandbox.linkTarget(worktrees) == elsewhere)
    }

    // MARK: Refusals

    @Test func buildRefusedWhenAChildOfCIsALink() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let elsewhere = sandbox.root + "/objects-elsewhere"
        try FileManager.default.moveItem(atPath: main.commonDirectory + "/objects", toPath: elsewhere)
        try FileManager.default.createSymbolicLink(atPath: main.commonDirectory + "/objects", withDestinationPath: elsewhere)
        let capture = HostGitLogCapture()
        let result = await HostGitNotices.$testCapture.withValue(capture) {
            await sandbox.readLocation(main, trust: sandbox.trust(recorded: [main.commonDirectory]))
        }
        #expect(result == .failure(.buildFailed))
        #expect(!FileManager.default.fileExists(atPath: Self.profilePath(main, admin: nil, sandbox)))
        let hash = HostGitNotices.repositoryHash(commonDirectory: main.commonDirectory)
        #expect(capture.lines.contains {
            $0.level == "notice" && $0.line == "hostgit.read.profile repo=\(hash) event=fallback reason=build-failed dropped=0"
        })
    }

    @Test func directoryInsideAgentRootRefused() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let exposed = URL(fileURLWithPath: sandbox.agent + "/data")
        let capture = HostGitLogCapture()
        let result = await HostGitNotices.$testCapture.withValue(capture) {
            await sandbox.readLocation(main, trust: sandbox.trust(recorded: [main.commonDirectory]), dataRoot: exposed)
        }
        #expect(result == .failure(.dataRootExposed))
        #expect(!FileManager.default.fileExists(atPath: sandbox.agent + "/data/host-git"))
        #expect(capture.lines.contains { $0.level == "notice" && $0.line.contains("event=fallback reason=data-root") })
    }

    @Test func unknownExtensionMakesProfileUnavailable() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        for (name, extensionKey) in [("future", "r1testfuture"), ("noop", "noop-v1")] {
            let main = try sandbox.repository(name)
            let config = main.commonDirectory + "/config"
            try sandbox.write(config, (sandbox.read(config) ?? "") + "[extensions]\n\t\(extensionKey) = true\n")
            let result = await sandbox.readLocation(main, trust: sandbox.trust(recorded: [main.commonDirectory]))
            #expect(result == .failure(.unknownExtension), "extensions.\(extensionKey)")
        }
        // A carried extension is not refused.
        let carried = try sandbox.repository("relative")
        try sandbox.git(["config", "extensions.relativeWorktrees", "true"], in: carried.workTree!)
        let profile = try await sandbox.readLocation(carried, trust: sandbox.trust(recorded: [carried.commonDirectory])).get()
        let listed = try sandbox.listing(profile.commonDirectory + "/config")
        #expect(value("extensions.relativeworktrees", in: listed) == "true")
    }

    /// Fix of delta review 5, MF2, in the builder (the review's test 3): a repository whose `extensions.refStorage` is
    /// anything but a plain format name, or whose partial-clone remote starts with `-`, gets M11 (`unknownExtension`), and
    /// a promisor remote whose name starts with `-` cannot be written (`unwritableEntry`); nothing is built. The plain
    /// values still build and are carried as they are.
    @Test func refStorageValueOtherThanAFormatNameIsRefused() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        // The user listing runs git in the work tree, which an older git refuses for these configs: a listing with no
        // entries keeps the build reaching the extension check.
        let base = sandbox.probe
        let probe: @Sendable ([String], String) async throws -> String = { arguments, cwd in
            if arguments.contains("--show-scope") { return "" }
            return try await base(arguments, cwd)
        }
        let outside = sandbox.root + "/other.git"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        let marker = try sandbox.marker("fetch")
        let refused: [(text: String, failure: HostGitProfileFailure)] = [
            ("[extensions]\n\trefStorage = files://\(outside)\n", .unknownExtension),
            ("[extensions]\n\trefStorage = reftable://\(outside)\n", .unknownExtension),
            ("[extensions]\n\trefStorage = files://../../other.git\n", .unknownExtension),
            ("[extensions]\n\trefStorage = files://\n", .unknownExtension),
            // Integration round 5a (class T): a declared `reftable` format is refused since round 6d (W2 item 1: the
            // builder names the extension `refstorage`; round 6e E2: with M15's text); it was a kept case before.
            ("[extensions]\n\trefStorage = reftable\n", .unknownExtension),
            ("[extensions]\n\trefStorage = FILES\n", .unknownExtension),
            ("[extensions]\n\trefStorage\n", .unknownExtension),
            // A URI first and a plain name last (git 2.56 would read the last): every value must be a name.
            ("[extensions]\n\trefStorage = files://\(outside)\n\trefStorage = files\n", .unknownExtension),
            ("[extensions]\n\tpartialClone = --upload-pack=\(marker)\n", .unknownExtension),
            ("[extensions]\n\tpartialClone\n", .unknownExtension),
            ("[remote \"--upload-pack=\(marker)\"]\n\tpromisor = true\n", .unwritableEntry),
            ("[remote \"-x\"]\n\tpartialCloneFilter = blob:none\n", .unwritableEntry),
        ]
        for (index, item) in refused.enumerated() {
            let main = try sandbox.repository("refused\(index)")
            let config = main.commonDirectory + "/config"
            try sandbox.write(config, (sandbox.read(config) ?? "") + "[core]\n\trepositoryformatversion = 1\n" + item.text)
            let result = await sandbox.readLocation(main, trust: sandbox.trust(recorded: [main.commonDirectory]), probe: probe)
            #expect(result == .failure(item.failure), "refused case \(index)")
            #expect(!FileManager.default.fileExists(atPath: Self.profilePath(main, admin: nil, sandbox)), "case \(index)")
        }
        #expect(sandbox.entryNames(outside).isEmpty)
        #expect(sandbox.markerWords().isEmpty)

        // Landing 1b, class P (A1): this location is governed by the origin pin, so the repository's `extensions.partialclone`
        // VALUE (git reads it as one more promisor remote) never reaches S/config: the key is absent, the repository is still
        // recognised as a partial clone (the mark is computed from its own entries before the drop). An exempt location still
        // carries the value: `OriginPinProfileTests.aPartialClonesPromisorCarriesNothingFromTheRepository`.
        let kept: [(text: String, key: String, value: String?)] = [
            ("[extensions]\n\trefStorage = files\n", "extensions.refstorage", "files"),
            ("[extensions]\n\tpartialClone = origin\n", "extensions.partialclone", nil),
        ]
        for (index, item) in kept.enumerated() {
            let main = try sandbox.repository("kept\(index)")
            let config = main.commonDirectory + "/config"
            try sandbox.write(config, (sandbox.read(config) ?? "") + "[core]\n\trepositoryformatversion = 1\n" + item.text)
            let result = await sandbox.readLocation(main, trust: sandbox.trust(recorded: [main.commonDirectory]), probe: probe)
            let profile = try result.get()
            #expect(value(item.key, in: try sandbox.listing(profile.commonDirectory + "/config")) == item.value, "kept \(index)")
            if item.key == "extensions.partialclone" {
                #expect(profile.repositoryMarksPartialClone, "the repository is no longer recognised as a partial clone")
            }
        }
    }

    // MARK: Sources of keys

    @Test func exemptLocationCarriesE7KeysOnly() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let workTree = try #require(main.workTree)
        let settings: [(String, String)] = try [
            ("core.sshCommand", sandbox.marker("repo-ssh")), ("credential.helper", sandbox.marker("repo-helper")),
            ("gpg.ssh.program", sandbox.marker("repo-gpg")), ("user.signingKey", "SIGNING-KEY-MARKER"),
            ("commit.gpgSign", "true"), ("core.fsmonitor", sandbox.marker("fsmonitor")),
            ("filter.repo.clean", sandbox.marker("clean")), ("core.hooksPath", sandbox.root + "/hooks"),
        ]
        for (key, value) in settings {
            try sandbox.git(["config", key, value], in: workTree)
        }
        try sandbox.write(sandbox.globalConfig, "[credential]\n\thelper = user-helper\n[core]\n\tsshCommand = user-ssh\n")

        let exempt = try await sandbox.readLocation(
            main, trust: sandbox.trust(recorded: [main.commonDirectory], exempt: [main.commonDirectory]), keeps: true
        ).get()
        let config = try sandbox.listing(exempt.commonDirectory + "/config")
        for key in ["core.sshcommand", "credential.helper", "gpg.ssh.program", "user.signingkey", "commit.gpgsign"] {
            #expect(keys(config).contains(key), "\(key) missing for an exempt location")
        }
        for key in ["core.fsmonitor", "filter.repo.clean", "core.hookspath"] {
            #expect(!keys(config).contains(key), "\(key) carried for an exempt location")
        }
        let global = try sandbox.listing(exempt.globalConfigPath)
        #expect(value("credential.helper", in: global) == "user-helper")
        #expect(value("core.sshcommand", in: global) == "user-ssh")

        let other = URL(fileURLWithPath: sandbox.root + "/data-not-exempt")
        let plain = try await sandbox.readLocation(
            main, trust: sandbox.trust(recorded: [main.commonDirectory]), keeps: false, dataRoot: other
        ).get()
        let plainConfig = try keys(sandbox.listing(plain.commonDirectory + "/config"))
        let plainGlobal = try keys(sandbox.listing(plain.globalConfigPath))
        for key in ["core.sshcommand", "credential.helper", "gpg.ssh.program", "user.signingkey", "commit.gpgsign"] {
            #expect(!plainConfig.contains(key) && !plainGlobal.contains(key), "\(key) carried without the exemption")
        }
    }

    @Test func userDriverDefinitionsCarriedFromOutsideAgentRootsOnly() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let agentFile = sandbox.agent + "/evil.gitconfig"
        try sandbox.write(agentFile, "[filter \"evil\"]\n\tclean = evil-clean\n[merge \"evil\"]\n\tdriver = evil-driver\n")
        try sandbox.write(
            sandbox.globalConfig,
            "[filter \"crypt\"]\n\tclean = user-clean\n\tsmudge = user-smudge\n[merge \"ours\"]\n\tdriver = true\n"
                + "[include]\n\tpath = \(agentFile)\n")
        let clean = try sandbox.marker("clean")
        try sandbox.git(["config", "filter.repo.clean", clean], in: main.workTree!)
        let profile = try await sandbox.readLocation(main, trust: sandbox.trust(recorded: [main.commonDirectory])).get()
        let global = try sandbox.listing(profile.globalConfigPath)
        #expect(value("filter.crypt.clean", in: global) == "user-clean")
        #expect(value("filter.crypt.smudge", in: global) == "user-smudge")
        #expect(value("merge.ours.driver", in: global) == "true")
        for key in ["filter.evil.clean", "merge.evil.driver", "filter.repo.clean", "include.path"] {
            #expect(!keys(global).contains(key), "\(key) in S/global")
        }
        let config = try keys(sandbox.listing(profile.commonDirectory + "/config"))
        #expect(!config.contains { $0.hasPrefix("filter.") || ($0.hasPrefix("merge.") && $0.hasSuffix(".driver")) })
    }

    @Test func globalFileHasExcludesAttributesAndCopiedDataKeysOnly() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        try sandbox.write(sandbox.home + "/ignore", "*.log\n")
        try sandbox.write(sandbox.agent + "/attrs", "* filter=evil\n")
        let pager = try sandbox.marker("pager")
        try sandbox.write(
            sandbox.globalConfig,
            "[core]\n\tautocrlf = input\n\texcludesFile = \(sandbox.home)/ignore\n\tattributesFile = \(sandbox.agent)/attrs\n"
                + "\tpager = \(pager)\n[user]\n\tname = User\n[http]\n\tproxy = http://proxy.invalid:3128\n")
        let profile = try await sandbox.readLocation(main, trust: sandbox.trust(recorded: [main.commonDirectory])).get()
        let global = try sandbox.listing(profile.globalConfigPath)
        #expect(value("core.autocrlf", in: global) == "input")
        #expect(value("core.excludesfile", in: global) == sandbox.home + "/ignore")
        #expect(value("user.name", in: global) == "User")
        #expect(value("http.proxy", in: global) == "http://proxy.invalid:3128")
        // Round 6d (item 5, delta review 7 F1): a user's file inside an agent-writable root is never named, and `S/global`
        // names the profile's own empty file in its place (it held no `core.attributesfile` before, so git fell back to
        // its default `git/attributes` file); staging is unavailable (`usersExcludesInsideRoot`).
        #expect(value("core.attributesfile", in: global) == profile.commonDirectory + "/info/attributes-none")
        #expect(profile.stagingUnavailable == .usersExcludesInsideRoot)
        #expect(!keys(global).contains("core.pager"))
        // The user's `http.*` is in `S/global` only, never in `S/config`.
        let config = try sandbox.listing(profile.commonDirectory + "/config")
        #expect(!keys(config).contains("http.proxy"))
    }

    @Test func repositoryExcludesFileOutsideRepositoryIsCopiedOrRefused() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let workTree = try #require(main.workTree)
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        let otherRoot = sandbox.agent + "/other"
        try FileManager.default.createDirectory(atPath: otherRoot, withIntermediateDirectories: true)
        let common = main.commonDirectory
        #expect(HostGitReadRepository.namedFileSource(workTree + "/x", location: main, trust: trust) == .copy)
        #expect(HostGitReadRepository.namedFileSource(common + "/info/exclude", location: main, trust: trust) == .copy)
        #expect(HostGitReadRepository.namedFileSource(common + "/info/attributes", location: main, trust: trust) == .copy)
        // Fifth review, S1: the repository's config is the agent's here, so nothing else is a source.
        #expect(HostGitReadRepository.namedFileSource(common + "/info/x", location: main, trust: trust) == .stagingUnavailable)
        #expect(HostGitReadRepository.namedFileSource(common + "/config", location: main, trust: trust) == .stagingUnavailable)
        #expect(HostGitReadRepository.namedFileSource(sandbox.home + "/x", location: main, trust: trust) == .stagingUnavailable)
        #expect(HostGitReadRepository.namedFileSource(otherRoot + "/x", location: main, trust: trust) == .stagingUnavailable)
        #expect(HostGitReadRepository.namedFileSource(
            workTree + "/../../home/x", location: main, trust: trust) == .stagingUnavailable)

        // Inside the work tree (relative to it, as git reads it): copied, and `S/config` names the copy.
        try sandbox.write(workTree + "/.myignore", "secret.txt\n")
        try sandbox.write(workTree + "/secret.txt", "s\n")
        try sandbox.git(["config", "core.excludesFile", ".myignore"], in: workTree)
        let inside = try await sandbox.readLocation(main, trust: trust).get()
        #expect(inside.stagingUnavailable == nil)
        let copy = inside.commonDirectory + "/info/excludes-repository"
        #expect(sandbox.read(copy) == "secret.txt\n")
        let insideConfig = try sandbox.listing(inside.commonDirectory + "/config")
        #expect(value("core.excludesfile", in: insideConfig) == copy)
        let status = try sandbox.profiled(["status", "--porcelain", "--untracked-files=all"], location: main, profile: inside)
        #expect(!status.stdout.contains("secret.txt"))

        // `<C>/info/attributes`, the fixed file of the common directory: copied.
        try sandbox.write(main.commonDirectory + "/info/attributes", "*.bin binary\n")
        try sandbox.git(["config", "core.attributesFile", main.commonDirectory + "/info/attributes"], in: workTree)
        let fixed = try await sandbox.readLocation(main, trust: trust).get()
        #expect(fixed.stagingUnavailable == nil)
        #expect(sandbox.read(fixed.commonDirectory + "/info/attributes-repository") == "*.bin binary\n")
        try sandbox.git(["config", "--unset", "core.attributesFile"], in: workTree)

        // Inside another agent-writable folder: the staging verbs are unavailable, and nothing names it.
        try sandbox.write(otherRoot + "/ignore", "*\n")
        try sandbox.git(["config", "core.excludesFile", otherRoot + "/ignore"], in: workTree)
        let capture = HostGitLogCapture()
        let refused = try await HostGitNotices.$testCapture.withValue(capture) {
            try await sandbox.readLocation(main, trust: trust).get()
        }
        #expect(refused.stagingUnavailable == .excludesOutsideRepository)
        #expect(!FileManager.default.fileExists(atPath: refused.commonDirectory + "/info/excludes-repository"))
        let refusedConfig = try sandbox.listing(refused.commonDirectory + "/config")
        #expect(!keys(refusedConfig).contains("core.excludesfile"))
        #expect(capture.lines.contains { $0.line.contains("event=refreshed reason=excludes-outside") })

        // Not a regular file (a FIFO in the work tree): unavailable too, without blocking.
        let fifo = workTree + "/ignore.fifo"
        #expect(mkfifo(fifo, 0o600) == 0)
        try sandbox.git(["config", "core.excludesFile", fifo], in: workTree)
        let special = try await sandbox.readLocation(main, trust: trust).get()
        #expect(special.stagingUnavailable == .excludesOutsideRepository)
    }

    /// Fix round 6c, G3 (entry E2 of h3-int-3b): a path inside the git or common directory is classified as such before the
    /// work tree is asked, for a main checkout (whose `C` lies inside its work tree, also in another letter case) and for a
    /// linked worktree (whose own admin directory `T` lies outside its work tree). Protects the
    /// `isInsideAdministrativeDirectory` condition of `namedFileSource`'s work-tree branch.
    @Test func namedFileSourceClassifiesGitAndCommonDirectoryBeforeTheWorkTree() throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let mainTree = try #require(main.workTree)
        let linked = try sandbox.worktree(of: main, at: "wt", branch: "wt")
        let linkedTree = try #require(linked.workTree)
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        let common = main.commonDirectory
        let admin = linked.gitDirectory
        func source(_ path: String, _ location: HostGitLocation) -> HostGitNamedFileSource {
            HostGitReadRepository.namedFileSource(path, location: location, trust: trust)
        }
        // Main checkout: `C` = `<W>/.git`, inside the work tree.
        #expect(source(mainTree + "/.git/config", main) == .stagingUnavailable)
        #expect(source(mainTree + "/.git/info/x", main) == .stagingUnavailable)
        #expect(source(mainTree + "/.git", main) == .stagingUnavailable)
        #expect(source(mainTree + "/sub/../.git/hooks/x", main) == .stagingUnavailable)
        #expect(source(mainTree + "/.GIT/config", main) == .stagingUnavailable, "folded: the same file on APFS")
        #expect(source(mainTree + "/.gitignore", main) == .copy, "a sibling name is no component of .git")
        #expect(source(mainTree + "/.git/info/exclude", main) == .copy)
        // Linked worktree: `T` = `<C>/worktrees/wt`, outside its work tree.
        #expect(source(linkedTree + "/x", linked) == .copy)
        #expect(source(common + "/info/exclude", linked) == .copy)
        #expect(source(common + "/info/attributes", linked) == .copy)
        #expect(source(common + "/config", linked) == .stagingUnavailable)
        #expect(source(admin + "/config.worktree", linked) == .stagingUnavailable)
        #expect(source(admin + "/info/exclude", linked) == .stagingUnavailable, "only C's fixed files are copied")
        #expect(source(admin + "/gitdir", linked) == .stagingUnavailable)
    }

    // MARK: Fix of review 5, S1: which files the copies in `S/info` come from

    /// A repository value naming a file outside the repository that is not the user's own value of the key: the
    /// staging verbs are unavailable (M11b), nothing is copied, and git never reads (or echoes) the file.
    @Test func repositoryNamedFileOutsideIsStagingUnavailable() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let workTree = try #require(main.workTree)
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        let privateFile = sandbox.home + "/private-notes"
        let token = "R1TOKEN" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        // As attributes, git prints the second token of the line on its error output (V, git 2.47.3).
        try sandbox.write(privateFile, "* \(token)!\n")
        for (key, copy) in [("core.attributesFile", "attributes-repository"), ("core.excludesFile", "excludes-repository")] {
            for spelled in [privateFile, "../../home/private-notes"] {
                try sandbox.git(["config", key, spelled], in: workTree)
                let profile = try await sandbox.readLocation(main, trust: trust).get()
                #expect(profile.stagingUnavailable == .excludesOutsideRepository)
                #expect(!FileManager.default.fileExists(atPath: profile.commonDirectory + "/info/" + copy))
                let config = try sandbox.listing(profile.commonDirectory + "/config")
                #expect(value(key.lowercased(), in: config) == nil)
                for file in sandbox.entryNames(profile.commonDirectory + "/info") {
                    #expect(!(sandbox.read(profile.commonDirectory + "/info/" + file) ?? "").contains(token))
                }
                let attributes = try sandbox.profiled(["check-attr", "-a", "a.txt"], location: main, profile: profile)
                #expect(!attributes.stderr.contains(token))
            }
            try sandbox.git(["config", "--unset", key], in: workTree)
        }
    }

    /// A work-tree source reached through a link (in its last component or in a folder on the way) is never read
    /// through it: the old `realpath` turned such a link into "a file outside every root", and copied the user's file.
    @Test func workTreeSourceThroughALinkIsRefused() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let workTree = try #require(main.workTree)
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        try sandbox.write(sandbox.home + "/ignore", "*.secret\n")
        try FileManager.default.createSymbolicLink(atPath: workTree + "/.linked", withDestinationPath: sandbox.home + "/ignore")
        try FileManager.default.createSymbolicLink(atPath: workTree + "/dir", withDestinationPath: sandbox.home)
        for spelled in [".linked", "dir/ignore"] {
            try sandbox.git(["config", "core.excludesFile", spelled], in: workTree)
            let profile = try await sandbox.readLocation(main, trust: trust).get()
            #expect(profile.stagingUnavailable == .excludesOutsideRepository)
            #expect(!FileManager.default.fileExists(atPath: profile.commonDirectory + "/info/excludes-repository"))
        }
        // The same file as a real file of the work tree: copied.
        try FileManager.default.removeItem(atPath: workTree + "/.linked")
        try sandbox.write(workTree + "/.linked", "*.secret\n")
        try sandbox.git(["config", "core.excludesFile", ".linked"], in: workTree)
        let copied = try await sandbox.readLocation(main, trust: trust).get()
        #expect(copied.stagingUnavailable == nil)
        #expect(sandbox.read(copied.commonDirectory + "/info/excludes-repository") == "*.secret\n")
    }

    /// The user's own value of the key (an entry of the user's global file, never the repository's): a repository naming
    /// that very file is copied; once the user's file names another one, the repository's value is refused again.
    @Test func repositoryNamingTheUsersOwnFileIsCopied() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let workTree = try #require(main.workTree)
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        let usersFile = sandbox.home + "/ignore"
        try sandbox.write(usersFile, "*.secret\n")
        try sandbox.write(sandbox.globalConfig, "[core]\n\texcludesFile = \(usersFile)\n")
        try sandbox.git(["config", "core.excludesFile", usersFile], in: workTree)
        try sandbox.write(workTree + "/x.secret", "s\n")
        let profile = try await sandbox.readLocation(main, trust: trust).get()
        #expect(profile.stagingUnavailable == nil)
        #expect(sandbox.read(profile.commonDirectory + "/info/excludes-repository") == "*.secret\n")
        let status = try sandbox.profiled(["status", "--porcelain", "--untracked-files=all"], location: main, profile: profile)
        #expect(!status.stdout.contains("x.secret"))

        // The user's file now names another file: the repository's value is no longer the user's.
        try sandbox.write(sandbox.home + "/other-ignore", "*.other\n")
        try sandbox.write(sandbox.globalConfig, "[core]\n\texcludesFile = \(sandbox.home)/other-ignore\n")
        let changed = try await sandbox.readLocation(main, trust: trust).get()
        #expect(changed.stagingUnavailable == .excludesOutsideRepository)
        #expect(!FileManager.default.fileExists(atPath: changed.commonDirectory + "/info/excludes-repository"))
    }

    /// The user's own global value, with no repository value at all, still reaches git through `S/global`.
    @Test func usersOwnGlobalExcludesStillHonoured() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let workTree = try #require(main.workTree)
        try sandbox.write(sandbox.home + "/ignore", "*.secret\n")
        try sandbox.write(sandbox.globalConfig, "[core]\n\texcludesFile = \(sandbox.home)/ignore\n")
        try sandbox.write(workTree + "/x.secret", "s\n")
        try sandbox.write(workTree + "/y.txt", "y\n")
        let profile = try await sandbox.readLocation(main, trust: sandbox.trust(recorded: [main.commonDirectory])).get()
        #expect(profile.stagingUnavailable == nil)
        let status = try sandbox.profiled(["status", "--porcelain", "--untracked-files=all"], location: main, profile: profile)
        #expect(!status.stdout.contains("x.secret"))
        #expect(status.stdout.contains("y.txt"))
    }

    /// A repository whose config no agent can write (outside every agent-writable root) keeps the old rule: a file
    /// outside every root is the user's and is copied.
    @Test func repositoryOutsideTheRootsKeepsItsOwnOutsideFile() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let own = try sandbox.repository(outside: "own")
        try sandbox.write(sandbox.home + "/attributes", "*.bin binary\n")
        try sandbox.git(["config", "core.attributesFile", sandbox.home + "/attributes"], in: own.workTree!)
        let profile = try await sandbox.readLocation(own, trust: sandbox.trust(recorded: [own.commonDirectory])).get()
        #expect(profile.stagingUnavailable == nil)
        #expect(sandbox.read(profile.commonDirectory + "/info/attributes-repository") == "*.bin binary\n")
        // A file inside an agent-writable root stays refused for it too.
        try sandbox.write(sandbox.agent + "/attributes", "*\n")
        try sandbox.git(["config", "core.attributesFile", sandbox.agent + "/attributes"], in: own.workTree!)
        let refused = try await sandbox.readLocation(own, trust: sandbox.trust(recorded: [own.commonDirectory])).get()
        #expect(refused.stagingUnavailable == .excludesOutsideRepository)
    }

    // MARK: Fix of review 5, S2: what git writes into `S/config` is re-derived

    @Test func gitWrittenProfileKeyIsReDerived() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let workTree = try #require(main.workTree)
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        let clean = try sandbox.marker("clean")
        try sandbox.write(main.gitDirectory + "/config.worktree", "[filter \"evil\"]\n\tclean = \(clean)\n")
        try sandbox.write(workTree + "/.gitattributes", "* filter=evil\n")
        let profile = try await sandbox.readLocation(main, trust: trust).get()
        let config = profile.commonDirectory + "/config"
        let rendered = sandbox.read(config)

        // git itself writes the extension into `S/config` (as `sparse-checkout` does), keeping `<C>/config` as it was.
        try sandbox.git(["config", "--file", config, "extensions.worktreeConfig", "true"], in: sandbox.root)
        let capture = HostGitLogCapture()
        let next = try await HostGitNotices.$testCapture.withValue(capture) {
            try await sandbox.readLocation(main, trust: trust).get()
        }
        #expect(profileLines(capture).contains { $0.contains("event=refreshed") })
        #expect(sandbox.read(config) == rendered)
        #expect(!keys(try sandbox.listing(config)).contains("extensions.worktreeconfig"))
        sandbox.clearMarkers()
        try sandbox.write(workTree + "/a.txt", "changed\n")
        let add = try sandbox.profiled(["add", "a.txt"], location: main, profile: next)
        #expect(add.status == 0, "\(add.stderr)")
        #expect(sandbox.markerWords().isEmpty, "a filter from the admin directory's config.worktree ran")

        // Unchanged files keep the fast path: nothing is logged.
        let quiet = HostGitLogCapture()
        _ = try await HostGitNotices.$testCapture.withValue(quiet) {
            try await sandbox.readLocation(main, trust: trust).get()
        }
        #expect(profileLines(quiet).isEmpty)
    }

    /// A repository whose own config sets `extensions.worktreeConfig` (and carried extensions beside it): the rendered
    /// `S/config` holds only the extensions 3.12.2 carries.
    @Test func renderedConfigHoldsOnlyTheCarriedExtensions() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let workTree = try #require(main.workTree)
        for (key, value) in [("extensions.worktreeConfig", "true"), ("extensions.preciousObjects", "true"),
                             ("core.repositoryformatversion", "1")] {
            try sandbox.git(["config", key, value], in: workTree)
        }
        try sandbox.git(["config", "--worktree", "user.name", "WorktreeName"], in: workTree)
        let profile = try await sandbox.readLocation(main, trust: sandbox.trust(recorded: [main.commonDirectory])).get()
        let carried: Set<String> = ["extensions.objectformat", "extensions.compatobjectformat", "extensions.refstorage",
                                    "extensions.partialclone", "extensions.preciousobjects",
                                    "extensions.relativeworktrees", "extensions.noop"]
        for file in ["config", HostGitReadRepository.worktreeKeysFileName, "global"] {
            let path = profile.commonDirectory + "/" + file
            guard FileManager.default.fileExists(atPath: path) else { continue }
            for key in keys(try sandbox.listing(path)) where key.hasPrefix("extensions.") {
                #expect(carried.contains(key), "\(key) in \(file)")
            }
        }
        let config = try sandbox.listing(profile.commonDirectory + "/config")
        #expect(value("extensions.preciousobjects", in: config) == "true")
        #expect(value("core.repositoryformatversion", in: config) == "1")
        let name = try sandbox.profiled(["config", "user.name"], location: main, profile: profile)
        #expect(name.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "WorktreeName")
    }

    // MARK: Fixes of review 5, M1, and of review 4, SF1: the moved keys reach no profile file

    @Test func autostashAndIndexReadingKeysReachNoProfileFile() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let workTree = try #require(main.workTree)
        let moved = ["rebase.autostash", "index.threads", "index.recordoffsettable", "index.recordendofindexentries"]
        for key in moved {
            try sandbox.git(["config", key, key == "index.threads" ? "8" : "true"], in: workTree)
        }
        try sandbox.write(
            sandbox.globalConfig,
            "[rebase]\n\tautoStash = true\n[index]\n\tthreads = 8\n\trecordOffsetTable = true\n"
                + "\trecordEndOfIndexEntries = true\n[user]\n\tname = User\n")
        let profile = try await sandbox.readLocation(main, trust: sandbox.trust(recorded: [main.commonDirectory])).get()
        let config = keys(try sandbox.listing(profile.commonDirectory + "/config"))
        let global = try sandbox.listing(profile.globalConfigPath)
        for key in moved {
            #expect(!config.contains(key), "\(key) in S/config")
            #expect(!keys(global).contains(key), "\(key) in S/global")
        }
        #expect(value("user.name", in: global) == "User")
    }

    // MARK: The repository format as git reads it (fix of the index guard's round)

    /// Each combination measured with git 2.47.3: the builder renders what makes `objectFormat(profile:)` say what real
    /// git says for the same repository config, or fails where git itself dies.
    @Test func repositoryFormatRenderedAsGitReadsIt() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let cases: [(name: String, text: String, format: HostGitObjectFormat?)] = [
            ("noversion", "[extensions]\n\tobjectformat = sha256\n", .sha1),
            ("leadingzero", "[core]\n\trepositoryformatversion = 01\n", .sha1),
            ("duplicate", "[core]\n\trepositoryformatversion = 1\n[extensions]\n\tobjectformat = sha256\n"
                + "\tobjectformat = sha1\n", .sha1),
            ("versionzero", "[core]\n\trepositoryformatversion = 0\n[extensions]\n\tobjectformat = sha1\n", nil),
        ]
        for item in cases {
            let main = try sandbox.repository(item.name)
            let config = main.commonDirectory + "/config"
            try sandbox.write(config, "[core]\n\tbare = false\n" + item.text)
            let plain = try runReadRepositoryGit(
                ["rev-parse", "--show-object-format"], cwd: main.workTree!, environment: sandbox.environment)
            // The user listing runs git in the work tree, which dies on a config git refuses: a listing with no entries
            // keeps the build reaching the format rule.
            let base = sandbox.probe
            let probe: @Sendable ([String], String) async throws -> String = { arguments, cwd in
                if arguments.contains("--show-scope") { return "" }
                return try await base(arguments, cwd)
            }
            let result = await sandbox.readLocation(main, trust: sandbox.trust(recorded: [main.commonDirectory]), probe: probe)
            guard let expected = item.format else {
                #expect(plain.status != 0, "\(item.name): git ran the repository")
                #expect(result == .failure(.unreadableConfig), "\(item.name)")
                continue
            }
            #expect(plain.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == expected.rawValue, "\(item.name)")
            let profile = try result.get()
            #expect(HostGitReadRepository.objectFormat(profile: profile) == expected, "\(item.name)")
            let profiled = try sandbox.profiled(["rev-parse", "--show-object-format"], location: main, profile: profile)
            #expect(profiled.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == expected.rawValue, "\(item.name)")
        }
    }

    /// A format other than the one this process last rendered for the repository is refused (one log line); a version
    /// raised from 0 to 1 is not (`fetch --filter` does that), and the original format is accepted again.
    @Test func changedObjectFormatRefused() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        // The user listing runs in the work tree; an empty one keeps it independent of how git reads the changed format.
        let base = sandbox.probe
        let probe: @Sendable ([String], String) async throws -> String = { arguments, cwd in
            if arguments.contains("--show-scope") { return "" }
            return try await base(arguments, cwd)
        }
        _ = try await sandbox.readLocation(main, trust: trust, probe: probe).get()
        // Edited as a file, from outside the repository: git in a SHA-1 repository told it is SHA-256 is not needed here.
        let file = main.commonDirectory + "/config"
        try sandbox.git(["config", "--file", file, "core.repositoryformatversion", "1"], in: sandbox.root)
        let raised = try await sandbox.readLocation(main, trust: trust, probe: probe).get()
        #expect(HostGitReadRepository.objectFormat(profile: raised) == .sha1)

        try sandbox.git(["config", "--file", file, "extensions.objectformat", "sha256"], in: sandbox.root)
        let capture = HostGitLogCapture()
        let hash = HostGitNotices.repositoryHash(commonDirectory: main.commonDirectory)
        for _ in 0..<2 {
            let refused = await HostGitNotices.$testCapture.withValue(capture) {
                await sandbox.readLocation(main, trust: trust, probe: probe)
            }
            #expect(refused == .failure(.unreadableConfig))
        }
        let changed = "hostgit.read.profile repo=\(hash) event=fallback reason=object-format-changed dropped=0"
        #expect(capture.lines.filter { $0.line == changed }.count == 1)
        // `S/config` still holds the format rendered before.
        #expect(HostGitReadRepository.objectFormat(profile: raised) == .sha1)

        try sandbox.git(["config", "--file", file, "--unset", "extensions.objectformat"], in: sandbox.root)
        let back = try await sandbox.readLocation(main, trust: trust, probe: probe).get()
        #expect(HostGitReadRepository.objectFormat(profile: back) == .sha1)
    }

    // MARK: Fix of review 5, N6: an in-place rewrite that keeps size and modification time

    @Test func inPlaceRewriteKeepingSizeAndTimeRefreshes() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        try sandbox.git(["config", "core.autocrlf", "false"], in: main.workTree!)
        let profile = try await sandbox.readLocation(main, trust: trust).get()
        let config = main.commonDirectory + "/config"
        var before = stat()
        #expect(lstat(config, &before) == 0)
        let text = try #require(sandbox.read(config)).replacingOccurrences(of: "autocrlf = false", with: "autocrlf = input")
        // Same size, same inode, modification time set back.
        let descriptor = open(config, O_WRONLY | O_TRUNC)
        #expect(descriptor >= 0)
        let bytes = Array(text.utf8)
        #expect(bytes.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) } == bytes.count)
        #if canImport(Darwin)
        var times = [before.st_atimespec, before.st_mtimespec]
        #else
        var times = [before.st_atim, before.st_mtim]
        #endif
        #expect(futimens(descriptor, &times) == 0)
        close(descriptor)
        var after = stat()
        #expect(lstat(config, &after) == 0)
        #expect(after.st_size == before.st_size && after.st_ino == before.st_ino)

        let next = try await sandbox.readLocation(main, trust: trust).get()
        #expect(next.commonDirectory == profile.commonDirectory)
        #expect(value("core.autocrlf", in: try sandbox.listing(next.commonDirectory + "/config")) == "input")
    }

    // MARK: Fix round 2: what the index guard parses, git's own writes, the re-derived files, the leftovers

    /// Every way the builder renders the two repository-format keys (fix round 1's `repositoryFormat`: no version, `0`,
    /// `1`, `01`, a key twice, `objectformat` dropped without a version, names in any case), beside other rendered shapes
    /// (an escaped subsection and value, a valueless entry, the include): the real builder's `S/config` parses with
    /// `objectFormat(profile:)` (the index guard's source) to the format profiled git reports.
    @Test func everyRenderedRepositoryFormatParses() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let base = sandbox.probe
        let probe: @Sendable ([String], String) async throws -> String = { arguments, cwd in
            if arguments.contains("--show-scope") { return "" }
            return try await base(arguments, cwd)
        }
        let others = "[remote \"we\\\"ird\"]\n\turl = \"back\\\\slash\\ttab\"\n[rerere]\n\tenabled\n"
            + "[extensions]\n\tworktreeConfig = true\n"
        let cases: [(text: String, format: HostGitObjectFormat)] = [
            ("", .sha1),
            ("[extensions]\n\tobjectformat = sha256\n", .sha1),
            ("[core]\n\trepositoryformatversion = 0\n", .sha1),
            ("[core]\n\trepositoryformatversion = 1\n", .sha1),
            ("[core]\n\trepositoryformatversion = 01\n", .sha1),
            ("[core]\n\trepositoryformatversion = 0\n\trepositoryformatversion = 1\n[extensions]\n\tobjectformat = sha256\n",
             .sha256),
            ("[core]\n\trepositoryformatversion = 1\n[extensions]\n\tobjectformat = sha1\n", .sha1),
            ("[core]\n\trepositoryformatversion = 1\n[extensions]\n\tobjectformat = sha256\n", .sha256),
            ("[core]\n\trepositoryformatversion = 1\n[extensions]\n\tobjectformat = sha256\n\tobjectformat = sha1\n", .sha1),
            ("[Core]\n\tRepositoryFormatVersion = 1\n[Extensions]\n\tObjectFormat = sha256\n", .sha256),
            ("[core]\n\trepositoryformatversion = 1\n[extensions]\n\tobjectformat = sha256\n" + others, .sha256),
        ]
        for (index, item) in cases.enumerated() {
            let main = try sandbox.repository("format\(index)")
            try sandbox.write(main.commonDirectory + "/config", "[core]\n\tbare = false\n" + item.text)
            try sandbox.write(main.gitDirectory + "/config.worktree", "[user]\n\tname = W\n")
            let result = await sandbox.readLocation(main, trust: sandbox.trust(recorded: [main.commonDirectory]), probe: probe)
            let profile = try result.get()
            #expect(HostGitReadRepository.objectFormat(profile: profile) == item.format, "case \(index)")
            let profiled = try sandbox.profiled(["rev-parse", "--show-object-format"], location: main, profile: profile)
            #expect(profiled.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == item.format.rawValue, "case \(index)")
        }
    }

    /// What git writes into `S/config` during a call, in its own unquoted style (as `push -u` writes an upstream), is a
    /// shape `objectFormat(profile:)` refuses; the next call's build sees bytes it did not render and renders the file
    /// again before that call (or the index guard) uses it.
    @Test func gitStyleWriteIntoProfileConfigIsRenderedAgain() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        let profile = try await sandbox.readLocation(main, trust: trust).get()
        #expect(HostGitReadRepository.objectFormat(profile: profile) == .sha1)
        let config = profile.commonDirectory + "/config"
        let rendered = sandbox.read(config)
        try sandbox.git(["config", "--file", config, "branch.main.remote", "origin"], in: sandbox.root)
        #expect(HostGitReadRepository.objectFormat(profile: profile) == nil)

        let capture = HostGitLogCapture()
        let next = try await HostGitNotices.$testCapture.withValue(capture) {
            try await sandbox.readLocation(main, trust: trust).get()
        }
        #expect(profileLines(capture).contains { $0.contains("event=refreshed") })
        #expect(sandbox.read(config) == rendered)
        #expect(HostGitReadRepository.objectFormat(profile: next) == .sha1)
    }

    /// Delta review 5's test 8: a key written into `S/global` or `S/config.worktree-carried` between builds, or a
    /// `config.worktree-carried` that the rendering leaves out, makes the next build refresh and restore the rendering.
    @Test func renderedBytesOfGlobalAndWorktreeKeysAreReDerived() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let workTree = try #require(main.workTree)
        for (key, value) in [("core.repositoryformatversion", "1"), ("extensions.worktreeConfig", "true")] {
            try sandbox.git(["config", key, value], in: workTree)
        }
        try sandbox.git(["config", "--worktree", "user.name", "WorktreeName"], in: workTree)
        try sandbox.write(sandbox.globalConfig, "[user]\n\temail = user@example.invalid\n")
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        let profile = try await sandbox.readLocation(main, trust: trust).get()
        for file in ["global", HostGitReadRepository.worktreeKeysFileName] {
            let path = profile.commonDirectory + "/" + file
            let rendered = try #require(sandbox.read(path))
            try sandbox.git(["config", "--file", path, "user.name", "Injected"], in: sandbox.root)
            let capture = HostGitLogCapture()
            _ = try await HostGitNotices.$testCapture.withValue(capture) {
                try await sandbox.readLocation(main, trust: trust).get()
            }
            #expect(profileLines(capture).contains { $0.contains("event=refreshed") }, "\(file)")
            #expect(sandbox.read(path) == rendered, "\(file)")
        }

        // A repository whose rendering has no included file: one that appears is removed.
        let plain = try sandbox.repository("plain")
        let plainTrust = sandbox.trust(recorded: [plain.commonDirectory])
        let plainProfile = try await sandbox.readLocation(plain, trust: plainTrust).get()
        let stray = plainProfile.commonDirectory + "/" + HostGitReadRepository.worktreeKeysFileName
        try sandbox.write(stray, "[user]\n\tname = Injected\n")
        _ = try await sandbox.readLocation(plain, trust: plainTrust).get()
        #expect(!FileManager.default.fileExists(atPath: stray))
    }

    /// Delta review 5, N14, and the runner's fix note: scratch entries a crash left in `P` (`.build-*`, `.read-*`,
    /// `.verify-*`) and in `S` (`.replay-before-*`, a copy of a config) are removed by the next refresh and by the launch
    /// sweep once they are old; a recent one (another process's call in flight) is kept.
    @Test func crashLeftoversAreSweptWhenOld() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let workTree = try #require(main.workTree)
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        let profile = try await sandbox.readLocation(main, trust: trust).get()
        let folder = parentPath(profile.commonDirectory)
        let old = Date(timeIntervalSinceNow: -3600)
        let copy = "[remote \"origin\"]\n\turl = https://example.invalid/x.git\n"

        func plant(_ names: [String], age: Date?) throws -> [String] {
            var paths: [String] = []
            for name in names {
                let path = name.hasPrefix(".replay-before-") ? profile.commonDirectory + "/" + name : folder + "/" + name
                if name.hasPrefix(".build-") {
                    try FileManager.default.createDirectory(atPath: path + "/info", withIntermediateDirectories: true)
                    try sandbox.write(path + "/config", copy)
                } else {
                    try sandbox.write(path, copy)
                }
                if let age { try FileManager.default.setAttributes([.modificationDate: age], ofItemAtPath: path) }
                paths.append(path)
            }
            return paths
        }
        let stale = try plant([".build-a", ".read-a", ".verify-a", ".replay-before-a"], age: old)
        let recent = try plant([".read-b", ".replay-before-b"], age: nil)

        // A refresh sweeps.
        try sandbox.git(["config", "core.autocrlf", "false"], in: workTree)
        _ = try await sandbox.readLocation(main, trust: trust).get()
        for path in stale { #expect(!FileManager.default.fileExists(atPath: path), "\(lastComponent(path)) kept") }
        for path in recent { #expect(FileManager.default.fileExists(atPath: path), "\(lastComponent(path)) removed") }

        // The launch sweep, for a folder it keeps.
        let staleAgain = try plant([".verify-c", ".replay-before-c"], age: old)
        let removed = await HostGitTrust.$override.withValue(trust) {
            await HostGitReadRepository.sweepUnrecordedRepositories(dataRoot: sandbox.dataRoot)
        }
        #expect(removed == 0)
        for path in staleAgain { #expect(!FileManager.default.fileExists(atPath: path), "\(lastComponent(path)) kept") }
        for path in recent { #expect(FileManager.default.fileExists(atPath: path), "\(lastComponent(path)) removed") }
        #expect(FileManager.default.fileExists(atPath: profile.commonDirectory + "/config"))
    }

    @Test func fifoInfoExcludeDoesNotBlock() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let exclude = main.commonDirectory + "/info/exclude"
        try? FileManager.default.removeItem(atPath: exclude)
        try FileManager.default.createDirectory(atPath: main.commonDirectory + "/info", withIntermediateDirectories: true)
        #expect(mkfifo(exclude, 0o600) == 0)
        let profile = try await sandbox.readLocation(main, trust: sandbox.trust(recorded: [main.commonDirectory])).get()
        #expect(!FileManager.default.fileExists(atPath: profile.commonDirectory + "/info/exclude"))

        // A regular one is copied.
        try FileManager.default.removeItem(atPath: exclude)
        try sandbox.write(exclude, "*.tmp\n")
        let copied = try await sandbox.readLocation(main, trust: sandbox.trust(recorded: [main.commonDirectory])).get()
        #expect(sandbox.read(copied.commonDirectory + "/info/exclude") == "*.tmp\n")
    }

    @Test func lockTimeoutsCapped() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        let config = main.commonDirectory + "/config"
        let original = sandbox.read(config) ?? ""
        try sandbox.write(config, original + "[core]\n\tfilesRefLockTimeout = 3600000\n\tpackedRefsTimeout = -1\n")
        let capped = try await sandbox.readLocation(main, trust: trust).get()
        let listed = try sandbox.listing(capped.commonDirectory + "/config")
        #expect(value("core.filesreflocktimeout", in: listed) == "5000")
        #expect(value("core.packedrefstimeout", in: listed) == "5000")

        try sandbox.write(config, original + "[core]\n\tfilesRefLockTimeout = 100\n\tpackedRefsTimeout = 2k\n")
        let kept = try await sandbox.readLocation(main, trust: trust).get()
        let keptListing = try sandbox.listing(kept.commonDirectory + "/config")
        #expect(value("core.filesreflocktimeout", in: keptListing) == "100")
        #expect(value("core.packedrefstimeout", in: keptListing) == "2k")
    }

    @Test func bareLocationConfigSaysBare() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let path = sandbox.agent + "/bare.git"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try sandbox.git(["init", "-q", "--bare", "-b", "main"], in: path)
        let common = canonicalPath(path)
        let bare = HostGitLocation(workTree: nil, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
        let profile = try await sandbox.readLocation(bare, trust: sandbox.trust(recorded: [common])).get()
        let listed = try sandbox.listing(profile.commonDirectory + "/config")
        #expect(listed.first == HostGitKeyValue(key: "core.bare", value: "true"))
        #expect(listed.filter { $0.key == "core.bare" }.count == 1)
        let answer = try sandbox.profiled(["rev-parse", "--is-bare-repository"], location: bare, profile: profile)
        #expect(answer.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true")
    }

    // MARK: The launch sweep

    @Test func launchSweepRemovesProfilesOfUnrecordedCommonDirectories() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let recordedTrust = sandbox.trust(recorded: [main.commonDirectory])
        let profile = try await sandbox.readLocation(main, trust: recordedTrust).get()
        let recordedFolder = parentPath(profile.commonDirectory)
        let hostGit = sandbox.data + "/host-git"

        let unrecorded = hostGit + "/0123456789abcdef"
        try FileManager.default.createDirectory(atPath: unrecorded + "/main/info", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: unrecorded + "/wt-fedcba9876543210", withIntermediateDirectories: true)
        let outside = sandbox.root + "/outside-target"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try sandbox.write(outside + "/keep.txt", "keep\n")
        // A link inside is removed as an entry; its target survives.
        try FileManager.default.createSymbolicLink(atPath: unrecorded + "/main/objects", withDestinationPath: outside)
        let untouched = [hostGit + "/journal/entry", hostGit + "/replay/entry", hostGit + "/index/entry",
                         hostGit + "/sdk/0123456789abcdef/main/config", hostGit + "/not-a-hash/main/config"]
        for file in untouched {
            try FileManager.default.createDirectory(atPath: parentPath(file), withIntermediateDirectories: true)
            try sandbox.write(file, "x\n")
        }
        if !FileManager.default.fileExists(atPath: hostGit + "/global") { try sandbox.write(hostGit + "/global", "") }

        let capture = HostGitLogCapture()
        let removed = await HostGitTrust.$override.withValue(recordedTrust) {
            await HostGitNotices.$testCapture.withValue(capture) {
                await HostGitReadRepository.sweepUnrecordedRepositories(dataRoot: sandbox.dataRoot)
            }
        }
        #expect(removed == 1)
        #expect(!FileManager.default.fileExists(atPath: unrecorded))
        #expect(sandbox.read(outside + "/keep.txt") == "keep\n")
        #expect(FileManager.default.fileExists(atPath: profile.commonDirectory + "/config"))
        for file in untouched + [hostGit + "/global"] {
            #expect(FileManager.default.fileExists(atPath: file), "\(file) was touched")
        }
        #expect(capture.lines.contains {
            $0.level == "info" && $0.line == "hostgit.read.profile repo=- event=swept reason=- dropped=1"
        })

        // With nothing recorded, the folder the trust kept goes too; the SDK's root never does.
        let none = sandbox.trust(recorded: [])
        let again = await HostGitTrust.$override.withValue(none) {
            await HostGitReadRepository.sweepUnrecordedRepositories(dataRoot: sandbox.dataRoot)
        }
        #expect(again == 1)
        #expect(!FileManager.default.fileExists(atPath: recordedFolder))
        #expect(FileManager.default.fileExists(atPath: hostGit + "/sdk/0123456789abcdef/main/config"))
    }

    // MARK: The no-location file

    @Test func noLocationGlobalHasUserDataKeysOnly() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let pager = try sandbox.marker("pager")
        let fsmonitor = try sandbox.marker("fsmonitor")
        let helper = try sandbox.marker("helper")
        try sandbox.write(
            sandbox.globalConfig,
            "[init]\n\tdefaultBranch = trunk\n[user]\n\tname = User\n[http]\n\tproxy = http://proxy.invalid:3128\n"
                + "[core]\n\tpager = \(pager)\n\tfsmonitor = \(fsmonitor)\n[credential]\n\thelper = \(helper)\n")
        let path = try await HostGitReadRepository.noLocationGlobal(
            userPrograms: .none, trust: sandbox.trust(recorded: []), dataRoot: sandbox.dataRoot, probe: sandbox.probe)
        #expect(path == sandbox.data + "/host-git/global")
        let listed = try sandbox.listing(path)
        #expect(value("init.defaultbranch", in: listed) == "trunk")
        #expect(value("user.name", in: listed) == "User")
        #expect(value("http.proxy", in: listed) == "http://proxy.invalid:3128")
        for key in ["core.pager", "core.fsmonitor", "credential.helper"] {
            #expect(!keys(listed).contains(key), "\(key)")
        }
    }

    @Test func noLocationGlobalCarriesTheUsersOwnKeysOnly() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let system = sandbox.root + "/etc/gitconfig"
        try FileManager.default.createDirectory(atPath: sandbox.root + "/etc", withIntermediateDirectories: true)
        try sandbox.write(system, "")
        let agentFile = sandbox.agent + "/included.gitconfig"
        try sandbox.write(agentFile, "")
        let listing = "system\0file:\(system)\0user.name\nSystem Name\0"
            + "global\0file:\(sandbox.globalConfig)\0user.email\nuser@example.invalid\0"
            + "global\0file:\(agentFile)\0user.name\nAgent Name\0"
            + "global\0file:\(sandbox.globalConfig)\0core.pager\nless\0"
            + "command\0command line:\0user.name\nCommand Name\0"
            + "global\0blob:0123abcd\0user.name\nBlob Name\0"
            + "global\0file:\(sandbox.root)/missing.gitconfig\0user.name\nMissing Name\0"
        let base = sandbox.probe
        let fake: @Sendable ([String], String) async throws -> String = { arguments, cwd in
            if arguments.contains("--show-scope") { return listing }
            return try await base(arguments, cwd)
        }
        // Integration round 5a (class T): since round 6d (W2 item 5) the file also names the user's effective excludes and
        // attributes files explicitly, here git's defaults below the sandbox's own HOME (bound, so that the developer's
        // home is never named).
        let path = try await HostGitReadRepository.$testUserFileEnvironment.withValue(["HOME": sandbox.home]) {
            try await HostGitReadRepository.noLocationGlobal(
                userPrograms: .none, trust: sandbox.trust(recorded: []), dataRoot: sandbox.dataRoot, probe: fake)
        }
        let written = try sandbox.listing(path)
        #expect(written == [
            HostGitKeyValue(key: "user.name", value: "System Name"),
            HostGitKeyValue(key: "user.email", value: "user@example.invalid"),
            HostGitKeyValue(key: "core.excludesfile", value: sandbox.home + "/.config/git/ignore"),
            HostGitKeyValue(key: "core.attributesfile", value: sandbox.home + "/.config/git/attributes"),
        ])
    }

    @Test func noLocationGlobalIsReadBackBeforeUse() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        try sandbox.write(sandbox.globalConfig, "[user]\n\tname = User\n")
        let base = sandbox.probe
        let lying: @Sendable ([String], String) async throws -> String = { arguments, cwd in
            if arguments.contains("--file") { return "user.name\nSomeone Else\0" }
            return try await base(arguments, cwd)
        }
        let hostGit = sandbox.data + "/host-git"
        await #expect(throws: HostGitProfileFailure.unwritableEntry) {
            try await HostGitReadRepository.noLocationGlobal(
                userPrograms: .none, trust: sandbox.trust(recorded: []), dataRoot: sandbox.dataRoot, probe: lying)
        }
        #expect(!FileManager.default.fileExists(atPath: hostGit + "/global"))
        #expect(!sandbox.entryNames(hostGit).contains { $0.hasPrefix(".global-") })

        // Integration round 5a (class T): round 6d (W2 item 5) adds the user's effective excludes and attributes files (git's
        // defaults below the sandbox's own HOME, bound here).
        let path = try await HostGitReadRepository.$testUserFileEnvironment.withValue(["HOME": sandbox.home]) {
            try await HostGitReadRepository.noLocationGlobal(
                userPrograms: .none, trust: sandbox.trust(recorded: []), dataRoot: sandbox.dataRoot, probe: base)
        }
        let written = try sandbox.listing(path)
        #expect(written == [
            HostGitKeyValue(key: "user.name", value: "User"),
            HostGitKeyValue(key: "core.excludesfile", value: sandbox.home + "/.config/git/ignore"),
            HostGitKeyValue(key: "core.attributesfile", value: sandbox.home + "/.config/git/attributes"),
        ])
        #expect(sandbox.entryNames(hostGit) == ["global"])
    }

    // MARK: Round 4a

    /// Item 3 (the supervisor's ruling on N7). The user's own global `core.excludesFile` or `core.attributesFile` that
    /// names a file inside an agent-writable root (a dotfiles repository opened as a sandboxed project) is not used, and
    /// staging is unavailable (M11b). Only the value git would use counts: an earlier value inside the root that a later
    /// one overrides refuses nothing. Moved out of the root, the file reaches git again. Protects `makeContent`'s
    /// `refusedUserKeys` and `isUsersFileInsideARoot`.
    @Test func usersOwnExcludesOrAttributesInsideAnAgentRootMakesStagingUnavailable() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        let dotfiles = sandbox.agent + "/dotfiles"
        try FileManager.default.createDirectory(atPath: dotfiles, withIntermediateDirectories: true)
        try sandbox.write(sandbox.home + "/ignore", "*.log\n")
        for key in ["excludesFile", "attributesFile"] {
            let inside = dotfiles + "/" + key
            try sandbox.write(inside, "*.secret\n")
            try sandbox.write(
                sandbox.globalConfig, "[core]\n\t\(key) = \(sandbox.home)/ignore\n\t\(key) = \(inside)\n")
            let profile = try await sandbox.readLocation(main, trust: trust).get()
            // Round 6d (honest-use review T4, M27): the user's own file has its own failure, `usersExcludesInsideRoot`
            // (was `excludesOutsideRepository`, whose text speaks of the repository's file). Round 6d item 5: `S/global`
            // names the profile's own empty file for the key, so git does not fall back to its default file either.
            #expect(profile.stagingUnavailable == .usersExcludesInsideRoot, "\(key)")
            let global = try sandbox.listing(profile.globalConfigPath)
            let none = key == "excludesFile" ? "excludes-none" : "attributes-none"
            #expect(value("core." + key.lowercased(), in: global) == profile.commonDirectory + "/info/" + none,
                    "\(key): only the profile's empty file stands in")
        }

        // An earlier value inside the root, overridden by the user's own later one outside it: nothing refused.
        try sandbox.write(
            sandbox.globalConfig,
            "[core]\n\texcludesFile = \(dotfiles)/excludesFile\n\texcludesFile = \(sandbox.home)/ignore\n")
        let overridden = try await sandbox.readLocation(main, trust: trust).get()
        #expect(overridden.stagingUnavailable == nil)
        #expect(value("core.excludesfile", in: try sandbox.listing(overridden.globalConfigPath)) == sandbox.home + "/ignore")

        // Moved out of the sandboxed project: used again, staging available.
        try sandbox.write(sandbox.globalConfig, "[core]\n\texcludesFile = \(sandbox.home)/ignore\n")
        let moved = try await sandbox.readLocation(main, trust: trust).get()
        #expect(moved.stagingUnavailable == nil)
        #expect(value("core.excludesfile", in: try sandbox.listing(moved.globalConfigPath)) == sandbox.home + "/ignore")
    }

    /// Item 5. The replay's copies a crash left in `host-git/replay` (`<UUID>` and git's `<UUID>.lock`) are removed when
    /// older than ten minutes, by a build or refresh and by the launch sweep. Recent ones (a replay in flight somewhere)
    /// and names of any other shape stay. A `replay` that is a link is never followed. Protects
    /// `ProfileBuilder.sweepReplayCopies` and its two call sites.
    @Test func replayLeftoversAreSweptWhenOld() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let workTree = try #require(main.workTree)
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        _ = try await sandbox.readLocation(main, trust: trust).get()
        let replay = sandbox.data + "/host-git/replay"
        try FileManager.default.createDirectory(atPath: replay, withIntermediateDirectories: true)
        let old = Date(timeIntervalSinceNow: -3600)
        let copy = "[remote \"origin\"]\n\turl = https://example.invalid/x.git\n"

        func plant(_ name: String, in folder: String = replay, age: Date?) throws -> String {
            let path = folder + "/" + name
            try sandbox.write(path, copy)
            if let age { try FileManager.default.setAttributes([.modificationDate: age], ofItemAtPath: path) }
            return path
        }
        let stale = [try plant(UUID().uuidString, age: old), try plant(UUID().uuidString + ".lock", age: old)]
        let kept = [try plant(UUID().uuidString, age: nil), try plant("notes", age: old),
                    try plant(UUID().uuidString.lowercased(), age: old)]

        // A refresh sweeps.
        try sandbox.git(["config", "core.autocrlf", "false"], in: workTree)
        _ = try await sandbox.readLocation(main, trust: trust).get()
        for path in stale { #expect(!FileManager.default.fileExists(atPath: path), "\(lastComponent(path)) kept") }
        for path in kept { #expect(FileManager.default.fileExists(atPath: path), "\(lastComponent(path)) removed") }

        // The launch sweep too.
        let again = try plant(UUID().uuidString, age: old)
        _ = await HostGitTrust.$override.withValue(trust) {
            await HostGitReadRepository.sweepUnrecordedRepositories(dataRoot: sandbox.dataRoot)
        }
        #expect(!FileManager.default.fileExists(atPath: again))
        for path in kept { #expect(FileManager.default.fileExists(atPath: path), "\(lastComponent(path)) removed") }

        // `replay` as a link to an outside folder: nothing there is touched.
        let outside = sandbox.root + "/outside-replay"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        let decoy = try plant(UUID().uuidString, in: outside, age: old)
        try FileManager.default.removeItem(atPath: replay)
        try FileManager.default.createSymbolicLink(atPath: replay, withDestinationPath: outside)
        _ = await HostGitTrust.$override.withValue(trust) {
            await HostGitReadRepository.sweepUnrecordedRepositories(dataRoot: sandbox.dataRoot)
        }
        #expect(FileManager.default.fileExists(atPath: decoy))
    }
}
#endif

// MARK: - Round 6d (worker W2): the builder's items 1, 5, 9 and 10

#if !os(Windows) && DEBUG
@Suite("Host git profile builder, round 6d")
struct HostGitReadRepositoryRoundSixDTests {
    /// Item 1 (delta review 6 R6-1): a repository inside an agent-writable root that declares `extensions.refStorage =
    /// reftable` in `<C>/config` while its `HEAD` looks like a files repository's (git then uses the reftable backend,
    /// measured on 2.47.3, and the resolver's `HEAD` check sees nothing) is refused: M11 with the extension's name, and the
    /// value never reaches `S/config`. Outside every root the same repository builds. Fails before this round: the inside
    /// build succeeded and carried the value.
    @Test func refStorageReftableDeclaredInsideARootIsRefused() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let inside = try sandbox.repository()
        let outside = try sandbox.repository(outside: "mine")
        for location in [inside, outside] {
            let workTree = try #require(location.workTree)
            let file = location.commonDirectory + "/config"
            try sandbox.git(["config", "--file", file, "core.repositoryformatversion", "1"], in: workTree)
            try sandbox.git(["config", "--file", file, "extensions.refStorage", "reftable"], in: workTree)
        }
        let trust = sandbox.trust(recorded: [inside.commonDirectory, outside.commonDirectory])
        #expect(await sandbox.readLocation(inside, trust: trust) == .failure(.unknownExtension))
        #expect(await HostGitReadRepository.unknownExtensionKey(commonDirectory: inside.commonDirectory)
                == "extensions.refstorage")
        let built = try await sandbox.readLocation(outside, trust: trust).get()
        #expect(value("extensions.refstorage", in: try sandbox.listing(built.commonDirectory + "/config")) == "reftable")
        // `files`, written out, is carried inside a root as before.
        try sandbox.git(
            ["config", "--file", inside.commonDirectory + "/config", "extensions.refStorage", "files"],
            in: try #require(inside.workTree))
        let files = try await sandbox.readLocation(inside, trust: trust).get()
        #expect(value("extensions.refstorage", in: try sandbox.listing(files.commonDirectory + "/config")) == "files")
    }

    /// Item 9 (honest-use review T6): the refusal of an unknown extension carries its name, the part after `extensions.`
    /// as git lists it (lower case), for the notice's keys and `HostGitRefusal.unknownExtension(name:)`. Fails before this
    /// round: there was no way to learn the name.
    @Test func unknownExtensionIsNamed() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let workTree = try #require(main.workTree)
        try sandbox.git(["config", "core.repositoryformatversion", "1"], in: workTree)
        try sandbox.git(["config", "extensions.submodulePathConfig", "true"], in: workTree)
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        #expect(await sandbox.readLocation(main, trust: trust) == .failure(.unknownExtension))
        let key = await HostGitReadRepository.unknownExtensionKey(commonDirectory: main.commonDirectory)
        #expect(key == "extensions.submodulepathconfig")
        #expect(HostGitNoticeTexts.extensionName(in: [key ?? ""]) == "submodulepathconfig")
    }

    /// Item 5 (delta review 7 F1): git's DEFAULT excludes and attributes files, read when the user's config names none,
    /// even with `GIT_CONFIG_GLOBAL` set (measured on 2.47.3). (a) Under `$XDG_CONFIG_HOME/git` inside an agent-writable
    /// root: staging unavailable (`usersExcludesInsideRoot`) and `S/global` names the profile's own empty files. (b) The
    /// `~/.config/git/ignore` default reached through a link into the root: the same. (c) Outside every root: `S/global`
    /// names the default file explicitly and staging stays available. Fails before this round: (a) and (b) built with
    /// staging available and no value in `S/global`, so git read the agent's file.
    @Test func defaultUserFilesAreCheckedAndNamedExplicitly() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let trust = sandbox.trust(recorded: [main.commonDirectory])
        func build(_ environment: [String: String]) async throws -> HostGitReadLocation {
            try await HostGitReadRepository.$testUserFileEnvironment.withValue(environment) {
                await HostGitReadRepository.readLocation(
                    for: main, userPrograms: .none, trust: trust, keepsRepositoryPrograms: false,
                    dataRoot: sandbox.dataRoot, probe: sandbox.probe)
            }.get()
        }
        // (a) XDG inside the root.
        let xdg = sandbox.agent + "/dotfiles"
        try FileManager.default.createDirectory(atPath: xdg + "/git", withIntermediateDirectories: true)
        try sandbox.write(xdg + "/git/ignore", "secret.env\n")
        let inside = try await build(["XDG_CONFIG_HOME": xdg, "HOME": sandbox.home])
        #expect(inside.stagingUnavailable == .usersExcludesInsideRoot)
        let insideGlobal = try sandbox.listing(inside.globalConfigPath)
        #expect(value("core.excludesfile", in: insideGlobal) == inside.commonDirectory + "/info/excludes-none")
        #expect(sandbox.read(inside.commonDirectory + "/info/excludes-none") == "")

        // (b) `~/.config/git/ignore` a link into the root.
        try FileManager.default.createDirectory(
            atPath: sandbox.home + "/.config/git", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: sandbox.home + "/.config/git/ignore", withDestinationPath: xdg + "/git/ignore")
        // The environment never changes in the app; here it does, so `<C>/config` is touched to make the builder refresh.
        try sandbox.git(["config", "core.autocrlf", "input"], in: try #require(main.workTree))
        let linked = try await build(["HOME": sandbox.home])
        #expect(linked.stagingUnavailable == .usersExcludesInsideRoot)

        // (c) Outside every root.
        try FileManager.default.removeItem(atPath: sandbox.home + "/.config/git/ignore")
        try sandbox.write(sandbox.home + "/.config/git/ignore", "*.log\n")
        let outside = try await build(["HOME": sandbox.home])
        #expect(outside.stagingUnavailable == nil)
        let outsideGlobal = try sandbox.listing(outside.globalConfigPath)
        #expect(value("core.excludesfile", in: outsideGlobal) == sandbox.home + "/.config/git/ignore")
        #expect(value("core.attributesfile", in: outsideGlobal) == sandbox.home + "/.config/git/attributes")
    }

    /// Item 5, the order git uses (`xdg_config_home_for`): `XDG_CONFIG_HOME` when set and not empty, else `HOME`'s
    /// `.config`, else none. Pure.
    @Test func defaultUserFileFollowsGitsOrder() {
        #expect(HostGitReadRepository.defaultUserFile("ignore", environment: ["XDG_CONFIG_HOME": "/x", "HOME": "/h"])
                == "/x/git/ignore")
        #expect(HostGitReadRepository.defaultUserFile("ignore", environment: ["XDG_CONFIG_HOME": "", "HOME": "/h"])
                == "/h/.config/git/ignore")
        #expect(HostGitReadRepository.defaultUserFile("attributes", environment: ["HOME": "/h"])
                == "/h/.config/git/attributes")
        #expect(HostGitReadRepository.defaultUserFile("ignore", environment: [:]) == nil)
    }

    /// Item 10a (honest-use review H1-1): a repository with an executable hook that is not a sample gets the
    /// `hooksSkipped` notice (detail `repository`) once; one with sample hooks only gets none. Detection reads names and
    /// modes only. Fails before this round: no notice existed.
    @Test func hooksSkippedNoticeOncePerRepository() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let plain = try sandbox.repository("plain")
        let hooked = try sandbox.repository("hooked")
        let hook = hooked.commonDirectory + "/hooks/pre-commit"
        try FileManager.default.createDirectory(
            atPath: hooked.commonDirectory + "/hooks", withIntermediateDirectories: true)
        try sandbox.write(hook, "#!/bin/sh\nexit 0\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)
        let trust = sandbox.trust(recorded: [plain.commonDirectory, hooked.commonDirectory])
        let capture = HostGitLogCapture()
        try await HostGitNotices.$testCapture.withValue(capture) {
            _ = try await sandbox.readLocation(plain, trust: trust).get()
            _ = try await sandbox.readLocation(hooked, trust: trust).get()
            // A second build of the same repository (its `S/config` touched so it refreshes) posts nothing more.
            try sandbox.git(["config", "core.autocrlf", "input"], in: try #require(hooked.workTree))
            _ = try await sandbox.readLocation(hooked, trust: trust).get()
        }
        let hooks = capture.notices.filter { $0.kind == .hooksSkipped }
        #expect(hooks.count == 1)
        #expect(hooks.first?.commonDirectory == hooked.commonDirectory)
        #expect(hooks.first?.detail == "repository")
    }

    /// Item 10b (honest-use review H2-3): the user's global config file itself reached through a link into an
    /// agent-writable root is dropped (as before) and now told, once per run, naming the recorded project whose folder
    /// holds it. Fails before this round: dropped silently.
    @Test func globalConfigThroughALinkIntoARootIsTold() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let main = try sandbox.repository()
        let dotfiles = try sandbox.repository("dotfiles")
        let target = try #require(dotfiles.workTree) + "/gitconfig"
        try sandbox.write(target, "[user]\n\tname = Dotfiles User\n")
        let link = sandbox.home + "/.gitconfig"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        let probe: @Sendable ([String], String) async throws -> String = { arguments, cwd in
            var environment = isolatedGitEnvironment(home: sandbox.home, globalConfig: link)
            environment["HOME"] = sandbox.home
            let result = try runReadRepositoryGit(arguments, cwd: cwd, environment: environment)
            guard result.status == 0 else { throw ReadRepositoryGitError(arguments: arguments, result: result) }
            return result.stdout
        }
        let trust = sandbox.trust(recorded: [main.commonDirectory, dotfiles.commonDirectory])
        let capture = HostGitLogCapture()
        let profile = try await HostGitNotices.$testCapture.withValue(capture) {
            try await sandbox.readLocation(main, trust: trust, probe: probe).get()
        }
        #expect(value("user.name", in: try sandbox.listing(profile.globalConfigPath)) == nil, "still dropped")
        let told = capture.notices.filter { $0.kind == .globalConfigIgnored }
        #expect(told.count == 1)
        #expect(told.first?.commonDirectory == dotfiles.commonDirectory)
    }
}
#endif

// MARK: - Helpers (private to this file)

#if !os(Windows)
private struct ReadRepositoryGitResult {
    let status: Int32
    let stdout: String
    let stderr: String
}

private struct ReadRepositoryGitError: Error, CustomStringConvertible {
    let arguments: [String]
    let result: ReadRepositoryGitResult
    var description: String { "git \(arguments.joined(separator: " ")) exited \(result.status): \(result.stderr)" }
}

/// Runs `git` directly (never through the app's runner) with exactly `environment`.
private func runReadRepositoryGit(
    _ arguments: [String], cwd: String, environment: [String: String]
) throws -> ReadRepositoryGitResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git"] + arguments
    process.currentDirectoryURL = URL(fileURLWithPath: cwd)
    process.environment = environment
    let output = Pipe()
    let errors = Pipe()
    process.standardOutput = output
    process.standardError = errors
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let stdout = output.fileHandleForReading.readDataToEndOfFile()
    let stderr = errors.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return ReadRepositoryGitResult(
        status: process.terminationStatus, stdout: String(decoding: stdout, as: UTF8.self),
        stderr: String(decoding: stderr, as: UTF8.self))
}

/// The environment with no repository, no system config and an empty global config.
private func isolatedGitEnvironment(home: String, globalConfig: String) -> [String: String] {
    var environment: [String: String] = [
        "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
        "HOME": home,
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": globalConfig,
        "GIT_TERMINAL_PROMPT": "0",
        "LANG": "C",
    ]
    if let temporary = ProcessInfo.processInfo.environment["TMPDIR"] { environment["TMPDIR"] = temporary }
    return environment
}

private func canonicalPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// A fresh temporary folder with an agent-writable root, a data root outside it, a user's home with a global config, a
/// marker file and marker programs.
private final class ReadRepositorySandbox: Sendable {
    let root: String
    let agent: String
    let data: String
    let home: String
    let globalConfig: String
    let markers: String

    var dataRoot: URL { URL(fileURLWithPath: data) }

    init() throws {
        TestProcessGuards.install()  // integration round 5a: the developer-free git settings (assigned item a)
        let base = NSTemporaryDirectory() + "/nucleic-r1-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        root = canonicalPath(base)
        agent = root + "/agent"
        data = root + "/data"
        home = root + "/home"
        globalConfig = home + "/gitconfig"
        markers = root + "/markers.txt"
        for folder in [agent, data, home, root + "/bin"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try Data().write(to: URL(fileURLWithPath: globalConfig))
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: root)
    }

    var environment: [String: String] { isolatedGitEnvironment(home: home, globalConfig: globalConfig) }

    @discardableResult
    func git(_ arguments: [String], in cwd: String, extra: [String: String] = [:]) throws -> ReadRepositoryGitResult {
        let result = try runReadRepositoryGit(
            arguments, cwd: cwd, environment: environment.merging(extra) { _, new in new })
        guard result.status == 0 else { throw ReadRepositoryGitError(arguments: arguments, result: result) }
        return result
    }

    /// git run in `profile` as the app's runner would run a profiled call (3.12.3): `GIT_DIR` the real git directory,
    /// `GIT_COMMON_DIR` the profile, `GIT_CONFIG_GLOBAL` its `global`, no system config.
    func profiled(
        _ arguments: [String], location: HostGitLocation, profile: HostGitReadLocation
    ) throws -> ReadRepositoryGitResult {
        var environment = isolatedGitEnvironment(home: home, globalConfig: profile.globalConfigPath)
        environment["GIT_DIR"] = location.gitDirectory
        environment["GIT_COMMON_DIR"] = profile.commonDirectory
        if let workTree = location.workTree {
            environment["GIT_WORK_TREE"] = workTree
        } else {
            // As the runner does for a bare location (`HostGitHardening.baseEnvironment`, integration round 4a, E4): with
            // `GIT_COMMON_DIR` set git ignores `core.bare` and would take the git directory as an implicit work tree.
            environment["GIT_IMPLICIT_WORK_TREE"] = "0"
        }
        return try runReadRepositoryGit(arguments, cwd: location.workTree ?? location.gitDirectory, environment: environment)
    }

    /// The builder's probe in these tests: git run directly, with this sandbox's global config and no system config.
    var probe: @Sendable ([String], String) async throws -> String {
        let environment = self.environment
        return { arguments, cwd in
            let result = try runReadRepositoryGit(arguments, cwd: cwd, environment: environment)
            guard result.status == 0 else { throw ReadRepositoryGitError(arguments: arguments, result: result) }
            return result.stdout
        }
    }

    /// A repository with one commit at `<agent>/<name>`; returns its main checkout's location.
    func repository(_ name: String = "repo") throws -> HostGitLocation {
        let workTree = agent + "/" + name
        try FileManager.default.createDirectory(atPath: workTree, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: workTree)
        try write(workTree + "/a.txt", "a\n")
        try git(["add", "a.txt"], in: workTree)
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-q", "-m", "init"], in: workTree)
        let canonical = canonicalPath(workTree)
        return HostGitLocation(
            workTree: canonical, gitDirectory: canonical + "/.git", commonDirectory: canonical + "/.git",
            isLinkedWorktree: false)
    }

    /// A repository with one commit at `<root>/<name>`, outside the agent-writable root (a repository no agent can
    /// write); returns its main checkout's location.
    func repository(outside name: String) throws -> HostGitLocation {
        let workTree = root + "/" + name
        try FileManager.default.createDirectory(atPath: workTree, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: workTree)
        try write(workTree + "/a.txt", "a\n")
        try git(["add", "a.txt"], in: workTree)
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-q", "-m", "init"], in: workTree)
        return HostGitLocation(
            workTree: workTree, gitDirectory: workTree + "/.git", commonDirectory: workTree + "/.git",
            isLinkedWorktree: false)
    }

    /// `git worktree add <agent>/<path> -b <branch>`; returns the linked worktree's location.
    func worktree(of main: HostGitLocation, at path: String, branch: String) throws -> HostGitLocation {
        let target = agent + "/" + path
        try git(["worktree", "add", "-q", target, "-b", branch], in: main.workTree!)
        let canonical = canonicalPath(target)
        let pointer = try String(contentsOfFile: canonical + "/.git", encoding: .utf8)
        let admin = pointer.replacingOccurrences(of: "gitdir: ", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        return HostGitLocation(
            workTree: canonical, gitDirectory: canonicalPath(admin), commonDirectory: main.commonDirectory,
            isLinkedWorktree: true)
    }

    func trust(recorded: [String], exempt: [String] = []) -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(
            recordedCommonDirectories: Set(recorded), agentWritableRoots: [agent], exemptCommonDirectories: Set(exempt))
    }

    func write(_ path: String, _ text: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    func read(_ path: String) -> String? {
        (try? Data(contentsOf: URL(fileURLWithPath: path))).map { String(decoding: $0, as: UTF8.self) }
    }

    /// A marker program that appends `word` to the marker file and passes standard input through.
    func marker(_ word: String) throws -> String {
        let path = root + "/bin/" + word + ".sh"
        try write(path, "#!/bin/sh\necho \(word) >> '\(markers)'\ncat\nexit 0\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    func markerWords() -> [String] {
        (read(markers) ?? "").split(separator: "\n").map(String.init)
    }

    func clearMarkers() {
        try? FileManager.default.removeItem(atPath: markers)
    }

    /// The entries of a config file as git lists them (`--file` follows no include).
    func listing(_ path: String) throws -> [HostGitKeyValue] {
        let output = try git(["config", "--file", path, "--null", "--list"], in: root).stdout
        return HostGitReadRepository.parseListing(Array(output.utf8))
    }

    func readLocation(
        _ location: HostGitLocation, trust: HostGitTrustSnapshot, keeps: Bool = false,
        userPrograms: HostGitUserPrograms = .none, dataRoot: URL? = nil,
        probe: (@Sendable ([String], String) async throws -> String)? = nil
    ) async -> Result<HostGitReadLocation, HostGitProfileFailure> {
        // Round 6d (item 5): git's default excludes and attributes files are looked for under this sandbox's home (no
        // `XDG_CONFIG_HOME`), never under the developer's own.
        await HostGitReadRepository.$testUserFileEnvironment.withValue(["HOME": home]) {
            await HostGitReadRepository.readLocation(
                for: location, userPrograms: userPrograms, trust: trust, keepsRepositoryPrograms: keeps,
                dataRoot: dataRoot ?? self.dataRoot, probe: probe ?? self.probe)
        }
    }

    func entryNames(_ folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted()
    }

    func linkTarget(_ path: String) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: path)
    }

    func inode(_ path: String) -> UInt64? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return UInt64(truncatingIfNeeded: info.st_ino)
    }
}

/// Real git reading back a text written by R1 (3.12.2's read-back), in a throwaway folder.
private func listedBack(_ text: String) throws -> [HostGitKeyValue] {
    let sandbox = try ReadRepositorySandbox()
    defer { sandbox.remove() }
    let file = sandbox.root + "/written.config"
    try sandbox.write(file, text)
    return try sandbox.listing(file)
}

private func keys(_ entries: [HostGitKeyValue]) -> [String] {
    entries.map(\.key)
}

/// The last value listed for `key`; nil when it is absent or valueless.
private func value(_ key: String, in entries: [HostGitKeyValue]) -> String? {
    entries.last(where: { $0.key == key })?.value
}

/// The `hostgit.read.profile` lines (LOG13) a capture holds.
private func profileLines(_ capture: HostGitLogCapture) -> [String] {
    capture.lines.map(\.line).filter { $0.hasPrefix("hostgit.read.profile ") }
}

private func lastComponent(_ path: String) -> String {
    URL(fileURLWithPath: path).lastPathComponent
}

/// A real directory by `lstat` (a link to one is not).
private func isRealDirectory(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
}

private func parentPath(_ path: String) -> String {
    URL(fileURLWithPath: path).deletingLastPathComponent().path
}

#endif

/// A flag set once, from any task.
private final class ReadRepositoryOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    /// True the first time only.
    func claim() -> Bool {
        lock.withLock {
            if done { return false }
            done = true
            return true
        }
    }
}

/// Counts the bodies inside a lock at once.
private actor ReadRepositoryOccupancy {
    private(set) var current = 0
    private(set) var highest = 0

    func enter() {
        current += 1
        highest = max(highest, current)
    }

    func leave() {
        current -= 1
    }
}

// MARK: - Fix 1 of review 4 (SF2): `objectFormat(profile:)`, the format git reads for a profiled call

#if !os(Windows)
@Suite("Host git app-owned profile: object format (fix 1 of review 4, SF2)")
struct HostGitReadRepositoryObjectFormatTests {
    /// The renderer's real output, parsed, for every case the parser distinguishes; and real git reading the same text
    /// as a repository's config agrees on each (a format, or a refusal where the parser says nil).
    @Test func renderedConfigGivesTheFormatGitReads() throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        func entry(_ key: String, _ value: String?) -> HostGitKeyValue { HostGitKeyValue(key: key, value: value) }
        let version1 = entry("core.repositoryformatversion", "1")
        let cases: [([HostGitKeyValue], HostGitObjectFormat?)] = [
            ([], .sha1),
            ([entry("core.repositoryformatversion", "0")], .sha1),
            ([version1], .sha1),
            ([version1, entry("extensions.objectformat", "sha1")], .sha1),
            ([version1, entry("extensions.objectFormat", "sha256")], .sha256),
            ([entry("Core.RepositoryFormatVersion", "1"), entry("user.name", "A \"quoted\" \\ name\twith tab"),
              entry("remote.origin.url", "https://example.invalid/x.git"), entry("extensions.objectformat", "sha256")],
             .sha256),
            // git refuses each of these repositories.
            ([entry("core.repositoryformatversion", "0"), entry("extensions.objectformat", "sha256")], nil),
            ([entry("core.repositoryformatversion", "2")], nil),
            ([version1, entry("extensions.objectformat", nil)], nil),
            ([version1, entry("extensions.objectformat", "sha512")], nil),
            ([version1, entry("extensions.objectformat", "SHA256")], nil),
        ]
        for (carried, expected) in cases {
            let text = try HostGitReadRepository.configText(
                carried: carried, exemptEntries: [], isBare: false, includesWorktreeKeys: false)
            #expect(try formatOfProfile(config: text, in: sandbox) == expected, "\(carried)")
            #expect(try formatGitReads(config: text, in: sandbox) == expected?.rawValue, "\(carried)")
        }
        // Stricter than git, by design: an `objectformat` with no version (git ignores the key and reads SHA-1), and a
        // key twice (git takes the last). Neither is a repository git creates, so the parser says nil.
        for stricter in [
            [entry("extensions.objectformat", "sha256")],
            [version1, version1],
            [version1, entry("extensions.objectformat", "sha256"), entry("extensions.objectformat", "sha256")],
        ] {
            let text = try HostGitReadRepository.configText(
                carried: stricter, exemptEntries: [], isBare: false, includesWorktreeKeys: false)
            #expect(try formatOfProfile(config: text, in: sandbox) == nil, "\(stricter)")
        }
    }

    /// git reads the repository format from `$GIT_COMMON_DIR/config` without following includes, so a format in the
    /// included `config.worktree-carried` is not git's, and not the parser's either.
    @Test func includedFileIsNotRead() throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let text = try HostGitReadRepository.configText(
            carried: [HostGitKeyValue(key: "core.repositoryformatversion", value: "1")], exemptEntries: [], isBare: false,
            includesWorktreeKeys: true)
        let included = [HostGitReadRepository.worktreeKeysFileName: "[extensions]\n\tobjectformat = \"sha256\"\n"]
        #expect(try formatOfProfile(config: text, in: sandbox, extraFiles: included) == .sha1)
        #expect(try formatGitReads(config: text, in: sandbox, extraFiles: included) == "sha1")
    }

    /// Anything the renderer never writes is nil, and so is a `config` that cannot be read.
    @Test func unrenderedOrUnreadableConfigIsNil() throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let shapes = [
            "[core]\nrepositoryformatversion = \"1\"\n",                 // no tab
            "[core]\n\trepositoryformatversion = 1\n",                   // unquoted
            "[core]\n\trepositoryformatversion = \"1\"",                 // no final newline
            "\trepositoryformatversion = \"1\"\n",                       // no section
            "# a comment\n[core]\n\tbare = \"false\"\n",                 // a comment
            "[core]\n\tbare = \"false\" ; trailing\n",                   // text after the value
            "[core]\n\tbare = \"fa\"lse\"\n",                             // an unescaped quote
            "[core]\n\tbare = \"\\q\"\n",                                // an escape git's writer never uses
            "[remote \"o\"x\"]\n\turl = \"u\"\n",                        // a subsection with an unescaped quote
            "[core]\n\n\tbare = \"false\"\n",                            // an empty line
        ]
        for text in shapes {
            #expect(try formatOfProfile(config: text, in: sandbox) == nil, "\(text)")
        }
        // No `config` in `S`; no `S`; `config` a link to a well-formed file (opened with `O_NOFOLLOW`).
        let empty = sandbox.root + "/S-empty"
        try FileManager.default.createDirectory(atPath: empty, withIntermediateDirectories: true)
        #expect(HostGitReadRepository.objectFormat(profile: profileAt(empty)) == nil)
        #expect(HostGitReadRepository.objectFormat(profile: profileAt(sandbox.root + "/S-missing")) == nil)
        let linked = sandbox.root + "/S-linked"
        try FileManager.default.createDirectory(atPath: linked, withIntermediateDirectories: true)
        try sandbox.write(sandbox.root + "/real-config", "[core]\n\tbare = \"false\"\n")
        try FileManager.default.createSymbolicLink(atPath: linked + "/config", withDestinationPath: sandbox.root + "/real-config")
        #expect(HostGitReadRepository.objectFormat(profile: profileAt(linked)) == nil)
    }

    /// Through the real builder: the `S` it builds for a SHA-1 and a SHA-256 repository gives each one's format, and git
    /// run as a profiled call in that `S` prints the same. A change of the rendering breaks this test.
    @Test func builtProfileGivesTheRepositorysFormat() async throws {
        let sandbox = try ReadRepositorySandbox()
        defer { sandbox.remove() }
        let sha1 = try sandbox.repository("sha1-repo")
        let workTree = sandbox.agent + "/sha256-repo"
        try FileManager.default.createDirectory(atPath: workTree, withIntermediateDirectories: true)
        try sandbox.git(["init", "-q", "-b", "main", "--object-format=sha256"], in: workTree)
        try sandbox.write(workTree + "/a.txt", "a\n")
        try sandbox.git(["add", "a.txt"], in: workTree)
        try sandbox.git(
            ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-q", "-m", "init"], in: workTree)
        let canonical = canonicalPath(workTree)
        let sha256 = HostGitLocation(
            workTree: canonical, gitDirectory: canonical + "/.git", commonDirectory: canonical + "/.git",
            isLinkedWorktree: false)
        for (location, expected) in [(sha1, HostGitObjectFormat.sha1), (sha256, .sha256)] {
            let profile = try await sandbox.readLocation(
                location, trust: sandbox.trust(recorded: [location.commonDirectory])).get()
            #expect(HostGitReadRepository.objectFormat(profile: profile) == expected)
            let printed = try sandbox.profiled(["rev-parse", "--show-object-format"], location: location, profile: profile)
            #expect(printed.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == expected.rawValue)
        }
    }
}

/// A read location whose `S` is `folder` (only `commonDirectory` matters to `objectFormat(profile:)`).
private func profileAt(_ folder: String) -> HostGitReadLocation {
    HostGitReadLocation(
        commonDirectory: folder, globalConfigPath: folder + "/global", requiredFilters: [], isPartialClone: false,
        partialCloneFetchMatchesPlainGit: true, stagingUnavailable: nil)
}

/// `objectFormat(profile:)` for an `S` holding `config` (and `extraFiles`), in a fresh folder of `sandbox`.
private func formatOfProfile(
    config: String, in sandbox: ReadRepositorySandbox, extraFiles: [String: String] = [:]
) throws -> HostGitObjectFormat? {
    let folder = sandbox.root + "/S-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    try sandbox.write(folder + "/config", config)
    for (name, text) in extraFiles { try sandbox.write(folder + "/" + name, text) }
    return HostGitReadRepository.objectFormat(profile: profileAt(folder))
}

/// What real git prints for `rev-parse --show-object-format` in a fresh repository whose `.git/config` is `config`
/// (`extraFiles` beside it); nil when git refuses the repository.
private func formatGitReads(
    config: String, in sandbox: ReadRepositorySandbox, extraFiles: [String: String] = [:]
) throws -> String? {
    let repo = sandbox.root + "/fmt-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
    try sandbox.git(["init", "-q", "-b", "main"], in: repo)
    try sandbox.write(repo + "/.git/config", config)
    for (name, text) in extraFiles { try sandbox.write(repo + "/.git/" + name, text) }
    let result = try runReadRepositoryGit(
        ["rev-parse", "--show-object-format"], cwd: repo, environment: sandbox.environment)
    return result.status == 0 ? result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
}
#endif
