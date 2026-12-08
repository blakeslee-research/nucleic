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

    /// Fix of review 5, S2's first line: the guard lets through only the extensions 3.12.2 carries, whatever the lists
    /// say, so no text function can write `extensions.worktreeConfig` or any other extension into a profile file.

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

    // MARK: Layout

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

    // MARK: Lifecycle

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

    // MARK: Fix of review 5, S1: which files the copies in `S/info` come from

    // MARK: Fix of review 5, S2: what git writes into `S/config` is re-derived

    // MARK: Fixes of review 5, M1, and of review 4, SF1: the moved keys reach no profile file

    // MARK: The repository format as git reads it (fix of the index guard's round)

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

    // MARK: Fix round 2: what the index guard parses, git's own writes, the re-derived files, the leftovers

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

    // MARK: The launch sweep

    // MARK: The no-location file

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

}
#endif

// MARK: - Round 6d (worker W2): the builder's items 1, 5, 9 and 10

#if !os(Windows) && DEBUG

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

private func lastComponent(_ path: String) -> String {
    URL(fileURLWithPath: path).lastPathComponent
}

private func parentPath(_ path: String) -> String {
    URL(fileURLWithPath: path).deletingLastPathComponent().path
}

#endif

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

#endif
