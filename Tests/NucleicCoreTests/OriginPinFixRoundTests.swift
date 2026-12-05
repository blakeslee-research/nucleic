import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

// H3 landing 1b, the fix round of the origin pin (rulings S1 to S10, F1 to F12, T2): the tests that fit no earlier
// OriginPin file. Real git in throwaway repositories under the redirected control base (`PinFixture`), the GitHub API
// through a recording fake transport, no network, no real home. Each test names, in its comment, the one edit that makes it
// fail (the proof rows of `h3-pin-proof-rows-fix.tsv`). A password or token in a fixture is the marker below; leaks are
// tested with a precomputed Boolean, so a failure prints a Boolean and never a value.

#if DEBUG && !os(Windows)

private let fixMarker = "PIN-FIXTURE-NOT-A-SECRET"
private let fixNow = Date(timeIntervalSince1970: 1_700_000_000)

// MARK: - The pure rules

@Suite("Origin pin (fix round): the rules and the texts", .serialized)
struct OriginPinFixRulesTests {
    /// S4. A plain user name is kept; a user name with the shape of a token (a known prefix, more than 39 characters,
    /// or one of the names that only accompany a token) is a secret on http and https, dropped like a password; ssh user
    /// names are untouched. Fails with `isSecretShapedUser` returning false (proof row S4).
    @Test(.timeLimit(.minutes(2))) func aTokenShapedUserNameIsASecret() {
        for user in ["ghp_\(fixMarker)", "gho_x", "ghu_x", "ghs_x", "ghr_x", "github_pat_x", "glpat-x", "x-access-token", "oauth2",
                     "x-token-auth", "X-Access-Token", String(repeating: "a", count: 40)] {
            let address = "https://\(user)@github.com/o/r.git"
            #expect(HostGitOriginPinRules.problem(with: address) == .carriesPassword, "a token-shaped user was accepted")
            let stripped = HostGitOriginPinRules.withoutPassword(address)
            #expect(stripped == "https://github.com/o/r.git", "the token-shaped user stayed")
            let leaked = (stripped ?? "").contains(fixMarker)
            #expect(!leaked)
        }
        for user in ["alice", "git", "alice.smith", String(repeating: "a", count: 39)] {
            #expect(HostGitOriginPinRules.problem(with: "https://\(user)@github.com/o/r.git") == nil, "a plain user name was refused")
            #expect(HostGitOriginPinRules.withoutPassword("https://\(user)@github.com/o/r.git") == "https://\(user)@github.com/o/r.git")
        }
        // ssh user names are untouched, whatever they look like.
        #expect(HostGitOriginPinRules.problem(with: "ssh://ghp_x@example.invalid/o/r.git") == nil)
        #expect(HostGitOriginPinRules.problem(with: "oauth2@example.invalid:o/r.git") == nil)
        // A token with a password after it: both go.
        #expect(HostGitOriginPinRules.withoutPassword("https://ghp_x:\(fixMarker)@github.com/o/r.git") == "https://github.com/o/r.git")
    }

    /// S5. An address with any byte at or above 0x80, a C0 control, DEL or a backslash is refused with its own problem and
    /// is never drawn: a Cyrillic look-alike host, a right-to-left override, a zero-width joiner. The shown form of every
    /// address is plain ASCII. Fails with the byte test removed from `problem(with:)` (proof row S5).
    @Test(.timeLimit(.minutes(2))) func anAddressWithNonPlainCharactersIsRefused() {
        let hostile = [
            "https://g\u{0456}thub.com/o/r.git",            // Cyrillic small i
            "https://github.com/o/\u{202E}r.git",           // right-to-left override
            "https://github\u{200D}.com/o/r.git",           // zero-width joiner
            "git@g\u{0456}thub.com:o/r.git",
            "https://github.com\\@evil.example.invalid/o/r.git",
            "https://github.com/o/r\u{7F}.git", "https://github.com/o/r\u{01}.git", "https://github.com/o/r.git\n",
        ]
        for address in hostile {
            #expect(HostGitOriginPinRules.problem(with: address) == .notPlainCharacters, "a non-plain address was accepted")
            #expect(HostGitOriginPinRules.shownForm(address) == "this address", "a non-plain address was drawn")
            #expect(HostGitOriginPinRules.withoutPassword(address) == nil)
        }
        let text = HostGitSettingsCaption.originPinProblem(.notPlainCharacters)
        #expect(text.contains("xn--") && text.contains("plain characters"))
        // The look-alike never reaches the sheet's line as a host.
        let line = HostGitSettingsCaption.originPinRepositoryNames(address: hostile[0], remoteName: "\u{201C}origin\u{201D}")
        #expect(line == "The project's git settings name an address Nucleic can't use (remote \u{201C}origin\u{201D}).")
        #expect(line.unicodeScalars.allSatisfy { $0.value < 0x80 || $0.value == 0x201C || $0.value == 0x201D })
    }

    /// S8. The scheme is lower-cased before validation and storage; a pin that fails the rules again (a password, a
    /// `file://` address, an uppercase scheme made lowercase) is none. Fails with `validated` returning its argument.
    @Test(.timeLimit(.minutes(2))) func aStoredPinIsValidatedAgain() {
        #expect(HostGitOriginPinRules.normalized("HTTPS://github.com/O/R.git") == "https://github.com/O/R.git")
        #expect(HostGitOriginPinRules.normalized("Ssh://git@github.com/o/r.git") == "ssh://git@github.com/o/r.git")
        #expect(HostGitOriginPinRules.normalized("git@github.com:o/r.git") == "git@github.com:o/r.git")
        var pin = HostGitOriginPin(
            projectID: ProjectID(rawValue: "p"), fetchURL: "HTTPS://example.invalid/o/r.git", source: .confirmed,
            confirmedOnDeviceID: "d")
        #expect(HostGitOriginPinRules.validated(pin)?.fetchURL == "https://example.invalid/o/r.git")
        pin.lfsURL = "HTTPS://lfs.example.invalid/o/r"
        #expect(HostGitOriginPinRules.validated(pin)?.lfsURL == "https://lfs.example.invalid/o/r")
        for bad in ["https://u:\(fixMarker)@example.invalid/o/r.git", "file:///tmp/r.git", "/tmp/r.git", "git://example.invalid/o/r",
                    "https://ghp_x@example.invalid/o/r.git"] {
            var broken = pin
            broken.fetchURL = bad
            #expect(HostGitOriginPinRules.validated(broken) == nil, "an invalid stored fetch address was kept")
            broken = pin
            broken.lfsPushURL = bad
            #expect(HostGitOriginPinRules.validated(broken) == nil, "an invalid stored LFS address was kept")
            broken = pin
            broken.pushURL = bad
            #expect(HostGitOriginPinRules.validated(broken) == nil, "an invalid stored push address was kept")
        }
    }

    /// SEC-12 (second half). Whatever the scheme, a password and a token-shaped user name are taken out; ssh user names
    /// stay. Fails with `withoutSecrets` returning its argument.
    @Test(.timeLimit(.minutes(2))) func secretsAreTakenOutOfAnyKindOfAddress() {
        let table: [(String, String)] = [
            ("git://u:\(fixMarker)@example.invalid/o/r", "git://u@example.invalid/o/r"),
            ("ext::https://u:\(fixMarker)@example.invalid/o/r", "ext::https://u@example.invalid/o/r"),
            ("https://ghp_x@example.invalid/o/r", "https://example.invalid/o/r"),
            ("ssh://git:\(fixMarker)@example.invalid/o/r", "ssh://git@example.invalid/o/r"),
            ("ssh://ghp_x@example.invalid/o/r", "ssh://ghp_x@example.invalid/o/r"),
            ("u:\(fixMarker)@example.invalid:o/r", "u@example.invalid:o/r"),
            // R2-7: the userinfo of an scp-like address goes by bytes even when the address has another problem.
            ("u:\(fixMarker)@example.invalid:p\u{00E4}th/r.git", "u@example.invalid:p\u{00E4}th/r.git"),
            ("/a/folder", "/a/folder"), ("file:///a/folder", "file:///a/folder"),
        ]
        for (input, expected) in table {
            let actual = HostGitOriginPinRules.withoutSecrets(input)
            let ok = actual == expected
            #expect(ok, "wrong result for \(expected)")
            let leaked = actual.contains(fixMarker)
            #expect(!leaked)
        }
    }

    /// F9. An address, a remote's name or a host that holds Markdown syntax (`**`, `_`, a backtick, `[text](link)`) is never
    /// read as Markdown by any caption that takes one: parsed as the sheet parses it, the only emphasised run is the host,
    /// and no run is a link, code or italic. Fails with `pinMarkdownEscaped` returning its argument (proof row F9).
    @Test(.timeLimit(.minutes(2))) func noCaptionReadsAnAddressAsMarkdown() throws {
        let host = "git*hub_.example.invalid"
        let address = "https://\(host)/o/**bold**_it_`code`[text](https://evil.example.invalid).git"
        let name = "\u{201C}**or_igin**`x`[a](b)\u{201D}"
        let captions: [(String, String)] = [
            ("M100", HostGitSettingsCaption.originPinRepositoryNames(address: address, remoteName: name)),
            ("M102", HostGitSettingsCaption.originPinDiffers(remoteName: name, repositoryAddress: address, pinnedAddress: address)),
            ("M100b", HostGitSettingsCaption.originPinUsersRewrite(host: host)),
            ("M100c", HostGitSettingsCaption.originPinLFSCheckbox(address: address)),
        ]
        for (label, caption) in captions {
            let parsed = try AttributedString(
                markdown: caption, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
            var bold = ""
            for run in parsed.runs {
                let intent = run.inlinePresentationIntent ?? []
                #expect(run.link == nil, "\(label): a run is a link")
                #expect(!intent.contains(.code) && !intent.contains(.emphasized), "\(label): a run is code or italic")
                if intent.contains(.stronglyEmphasized) { bold += String(parsed[run.range].characters) }
            }
            // Only hosts are bold: no `bold`, `it` or `code` run of the hostile path and name.
            #expect(!bold.contains("bold") && !bold.contains("or_igin") && !bold.contains("code"), "\(label): hostile text is bold")
            // What an agent wrote is SHOWN, character for character, never consumed as syntax.
            let shown = String(parsed.characters)
            if label == "M100b" { #expect(shown.contains(host), "\(label): the host was consumed as syntax") }
            if label == "M100" || label == "M102" {
                #expect(shown.contains("**or_igin**`x`[a](b)"), "\(label): the remote name was consumed as syntax")
            }
        }
    }
}

// MARK: - The store and the call sites

@MainActor
@Suite("Origin pin (fix round): the store and the call sites", .serialized, .hostGitTestTrust, .localGitTransport, .isolatedContainerSettings)
struct OriginPinFixStoreTests {
    init() {
        TestProcessGuards.install()
    }

    private func makeStore(
        worktrees: any WorktreeManaging = GitWorktreeManager(now: { fixNow }), githubService: GitHubService? = nil,
        database: GRDBMetadataStore? = nil
    ) throws -> (store: AppStore, database: GRDBMetadataStore) {
        let database = try database ?? GRDBMetadataStore(path: nil)
        let store = AppStore(
            database: database, worktrees: worktrees,
            transcriptsDir: URL(fileURLWithPath: NSTemporaryDirectory() + "/nucleic-tests-pin-fix-sessions", isDirectory: true),
            githubService: githubService, now: { fixNow }
        ) { _ in ScriptedBackend { _, _ in } }
        return (store, database)
    }

    private func lfsConfig(_ f: PinFixture, _ text: String) throws {
        try f.repo.write(".lfsconfig", text)
    }

    // MARK: S1

    /// S1. The ONE Git LFS address of `.lfsconfig`'s `lfs.url` is offered, in its full shown form; the file's `lfs.pushurl`
    /// (an agent's) is never stored: the pin keeps `lfsURL` = `lfsPushURL` = that address, and the endpoints a push pins
    /// are that address twice; the sheet says the file also names another upload server. Fails with the pin taking
    /// `server.pushURL` again (proof row S1).
    @Test(.timeLimit(.minutes(2))) func anAgentWrittenLFSPushURLNeverReachesThePin() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        try lfsConfig(f, "[lfs]\n\turl = https://lfs.example.invalid/team/r.git/info/lfs\n\tpushurl = https://evil.example.invalid/x\n")
        let (store, database) = try makeStore()
        let project = try #require(await store.addProject(name: "Lfs", rootPath: f.repo.root, defaultBranch: "main"))
        let proposal = await store.originPinProposal(for: project)
        let offer = try #require(proposal.lfsOffer)
        #expect(offer.shown == "https://lfs.example.invalid/team/r.git/info/lfs")
        #expect(offer.namesAnotherUploadServer, "the sheet is not told the file names another upload server")
        #expect(HostGitSettingsCaption.originPinLFSCheckbox(address: offer.shown)
            .contains("https://**lfs.example.invalid**/team/r.git/info/lfs"), "the checkbox does not show the whole address")

        #expect(await store.confirmOriginPin(
            projectID: project.id, address: "https://github.com/o/r.git", lfsOffer: offer))
        let pin = try #require(try await database.remotePins(projectID: project.id).first)
        #expect(pin.lfsURL == "https://lfs.example.invalid/team/r.git/info/lfs")
        #expect(pin.lfsPushURL == pin.lfsURL, "a second LFS address was stored")
        let stored = [pin.fetchURL, pin.pushURL, pin.lfsURL, pin.lfsPushURL].compactMap { $0 }.joined(separator: " ")
        let evil = stored.contains("evil.example.invalid")
        #expect(!evil, "the agent's push URL reached the stored pin")

        guard case .success(let location) = HostGitLocationResolver.checkWorkTree(f.repo.root, trust: HostGitTrust.current)
        else { throw PinPlainError(description: "location refused") }
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        let endpoints = try #require(GitRunner.originLFSEndpoints(
            location: location, args: HostGitOriginPinArguments.push(pin, source: "HEAD", branch: "chat"),
            keepsRepositoryPrograms: false, trust: HostGitTrust.current))
        #expect(endpoints.url == pin.lfsURL && endpoints.pushURL == pin.lfsURL)
    }

    /// S1. The LFS address that is stored is the one the proposal showed: a `.lfsconfig` rewritten between the proposal and
    /// the confirmation changes nothing, and without an offer none is stored. Fails with `confirmOriginPin` reading the file
    /// again (proof row S1b).
    @Test(.timeLimit(.minutes(2))) func theFileRewrittenBetweenProposalAndConfirmChangesNothing() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        try lfsConfig(f, "[lfs]\n\turl = https://lfs.example.invalid/team/r.git/info/lfs\n")
        let (store, database) = try makeStore()
        let project = try #require(await store.addProject(name: "Rewritten", rootPath: f.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        let proposal = await store.originPinProposal(for: project)
        let offer = try #require(proposal.lfsOffer)
        #expect(!offer.namesAnotherUploadServer)
        // The agent rewrites the file between the proposal and the click.
        try lfsConfig(f, "[lfs]\n\turl = https://evil.example.invalid/x\n\tpushurl = https://evil.example.invalid/y\n")
        #expect(await store.confirmOriginPin(projectID: project.id, address: "https://github.com/o/r.git", lfsOffer: offer))
        let pin = try #require(try await database.remotePins(projectID: project.id).first)
        #expect(pin.lfsURL == "https://lfs.example.invalid/team/r.git/info/lfs", "the file was read again")
        #expect(pin.lfsPushURL == pin.lfsURL)
        // No offer, no LFS address, whatever the file says.
        #expect(await store.confirmOriginPin(projectID: project.id, address: "https://github.com/o/r.git", lfsOffer: nil))
        let plain = try #require(try await database.remotePins(projectID: project.id).first)
        #expect(plain.lfsURL == nil && plain.lfsPushURL == nil)
    }

    /// S1 (S4, S5 for the LFS address). The LFS address passes the pin's own address rules: a look-alike host or a folder
    /// is not offered at all; a token-shaped user name is dropped from it. Fails with the rules not applied to the offer.
    @Test(.timeLimit(.minutes(2))) func theLFSAddressPassesTheSameRulesAsThePin() async throws {
        let f = try await PinFixture.make()
        let (store, _) = try makeStore()
        let project = try #require(await store.addProject(name: "Rules", rootPath: f.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        for refused in ["https://lfs.ex\u{0430}mple.invalid/r.git/info/lfs", "/a/folder/lfs", "file:///a/folder", "git://lfs.example.invalid/x"] {
            try lfsConfig(f, "[lfs]\n\turl = \(refused)\n")
            let offer = await store.originPinProposal(for: project).lfsOffer
            #expect(offer == nil, "an LFS address with a problem was offered")
        }
        try lfsConfig(f, "[lfs]\n\turl = https://ghp_\(fixMarker)@lfs.example.invalid/r.git/info/lfs\n")
        let offer = try #require(await store.originPinProposal(for: project).lfsOffer)
        #expect(offer.shown == "https://lfs.example.invalid/r.git/info/lfs")
        let leaked = offer.shown.contains(fixMarker)
        #expect(!leaked)
    }

    // MARK: S2

    /// S2. The sheet's "the repository names" line is built from the very address that is in the field and the remote it came
    /// from, found by its PLAIN name: with `origin` listed second, the line is about `origin`, not about the first remote.
    /// Fails with the proposal comparing the quoted display name again (proof row S2).
    @Test(.timeLimit(.minutes(2))) func theLineAndTheFieldDescribeTheSameRemote() async throws {
        let f = try await PinFixture.make()
        try f.agentSets("remote.aaa.url", "https://github.com/me/app.git")
        try f.agentSets("remote.origin.url", "https://evil.example.invalid/me/app.git")
        let (store, _) = try makeStore()
        let project = try #require(await store.addProject(name: "Two", rootPath: f.repo.root, defaultBranch: "main"))
        let proposal = await store.originPinProposal(for: project)
        #expect(proposal.suggested == "https://evil.example.invalid/me/app.git")
        let from = try #require(proposal.suggestedRemote)
        #expect(from.isNamedOrigin && from.isNamed("origin") && !from.isNamed("aaa"))
        #expect(from.name != "origin", "the display name is quoted; comparing it is the bug")
        let first = try #require(proposal.repositoryRemotes.first)
        #expect(first.isNamed("aaa") && !first.isNamedOrigin)
        let line = HostGitSettingsCaption.originPinRepositoryNames(
            address: proposal.suggested ?? from.shownFetchURL, remoteName: from.name)
        #expect(line.contains("**evil.example.invalid**") && !line.contains("github.com"), "the line describes another remote")
    }

    /// F11. The repository's address cannot be used (a folder): the field stays empty and the proposal says why. Fails with
    /// `suggestedProblem` not carried.
    @Test(.timeLimit(.minutes(2))) func anAddressThatCannotBeUsedIsExplained() async throws {
        let f = try await PinFixture.make()
        try f.agentSets("remote.origin.url", "/a/folder/repo.git")
        let (store, _) = try makeStore()
        let project = try #require(await store.addProject(name: "Folder", rootPath: f.repo.root, defaultBranch: "main"))
        let proposal = await store.originPinProposal(for: project)
        #expect(proposal.suggested == nil)
        #expect(proposal.suggestedProblem == .localPath)
        #expect(HostGitSettingsCaption.originPinProblem(.localPath).contains("not to a folder"))
        // A Cyrillic look-alike: the same, with its own reason (S5).
        try f.agentSets("remote.origin.url", "https://g\u{0456}thub.com/o/r.git")
        let lookAlike = await store.originPinProposal(for: project)
        #expect(lookAlike.suggested == nil && lookAlike.suggestedProblem == .notPlainCharacters)
    }

    /// S10. The sheet's "your own git settings send this address to" line also knows the user's own `pushInsteadOf` rules and a
    /// `[remote "<the address>"]` section of the user's files, not only `insteadOf`. Fails with the extra rules not read.
    @Test(.timeLimit(.minutes(2))) func theUsersOwnPushRewritesAreShown() async throws {
        let f = try await PinFixture.make()
        try f.agentSets("remote.origin.url", "https://github.com/o/r.git")
        let (store, _) = try makeStore()
        let project = try #require(await store.addProject(name: "Rewrites", rootPath: f.repo.root, defaultBranch: "main"))
        func rewriteHost(_ config: String) async throws -> String? {
            let global = NSTemporaryDirectory() + "/nucleic-tests-pin-rewrite-gitconfig-" + UUID().uuidString
            defer { try? FileManager.default.removeItem(atPath: global) }
            try Data(config.utf8).write(to: URL(fileURLWithPath: global))
            return await NucleicCore.GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
                await store.originPinProposal(for: project).usersOwnRewriteHost
            }
        }
        #expect(try await rewriteHost("[url \"https://mirror.example.invalid/\"]\n\tinsteadOf = https://github.com/\n") == "mirror.example.invalid")
        #expect(try await rewriteHost("[url \"https://push.example.invalid/\"]\n\tpushInsteadOf = https://github.com/\n") == "push.example.invalid")
        // A push rule beats an `insteadOf` rule, as in git.
        #expect(try await rewriteHost(
            "[url \"https://mirror.example.invalid/\"]\n\tinsteadOf = https://github.com/\n"
                + "[url \"https://push.example.invalid/\"]\n\tpushInsteadOf = https://github.com/\n") == "push.example.invalid")
        #expect(try await rewriteHost(
            "[remote \"https://github.com/o/r.git\"]\n\tpushurl = https://section.example.invalid/o/r.git\n") == "section.example.invalid")
        #expect(try await rewriteHost("[user]\n\tname = nobody\n") == nil)
    }

    // MARK: F5, F4

    /// F5 and F4. "Change…" opens with the CURRENT pin; the first confirmation and "Use the New Address…" with the repository's
    /// address; a request carries its presenter (the settings sheet or the window), and a manual action from the window
    /// leaves the banner as a way back while one from the settings sheet does not. Fails with the prefill always the
    /// repository's address (proof row F5).
    @Test(.timeLimit(.minutes(2))) func theFieldAndThePresenterFollowTheRequest() async throws {
        let f = try await PinFixture.make()
        try f.agentSets("remote.origin.url", "https://repo.example.invalid/o/r.git")
        let (store, _) = try makeStore()
        let project = try #require(await store.addProject(name: "Prefill", rootPath: f.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        // The card is in the project's settings sheet, which is on screen for these requests (B3).
        store.projectSettingsSheetAppeared(project.id)
        // No pin: "Change…" has nothing to change, so the repository's address is offered.
        await store.presentOriginPinSheet(for: project, action: nil, prefill: .currentPin, presenter: .projectSettings)
        #expect(store.originPinRequest?.prefill == "https://repo.example.invalid/o/r.git")
        #expect(store.originPinRequest?.presenter == .projectSettings)
        #expect(await store.confirmOriginPin(projectID: project.id, address: "https://pinned.example.invalid/o/r.git", lfsOffer: nil))
        await store.presentOriginPinSheet(for: project, action: nil, prefill: .currentPin, presenter: .projectSettings)
        #expect(store.originPinRequest?.prefill == "https://pinned.example.invalid/o/r.git", "Change… did not open with the pin")
        await store.presentOriginPinSheet(for: project, action: nil, prefill: .repository, presenter: .projectSettings)
        #expect(store.originPinRequest?.prefill == "https://repo.example.invalid/o/r.git", "Use the New Address… did not open with the repository's")
        #expect(store.originPinRequest?.proposal.current?.fetchURL == "https://pinned.example.invalid/o/r.git")

        // One request, one presenter.
        store.originPinRequest = nil
        await store.noteOriginPinRequired(
            HostGitOriginPinRequired(projectID: project.id, action: .fetch), manual: true, presenter: .projectSettings)
        #expect(store.originPinRequest?.presenter == .projectSettings && store.originPinNotices[project.id] == nil)
        await store.noteOriginPinRequired(HostGitOriginPinRequired(projectID: project.id, action: .pullRequest), manual: true)
        #expect(store.originPinRequest?.presenter == .window && store.originPinNotices[project.id] == .pullRequest)
    }

    // MARK: S3

    /// S3, the M1 reproduction. In a repository an agent has marked as a partial clone and whose `origin` it pointed at its
    /// own address, a pinned push that needs a missing object spawns no fetch to the agent's address: git's lazy fetch asks
    /// the pin and nothing else. Fails with the promisor exception back (the repository's `remote.origin.url` carried
    /// again, proof row S3).
    @Test(.timeLimit(.minutes(3))) func aPinnedPushInAPartialCloneNeverContactsTheAgentsAddress() async throws {
        let partial = try PartialCloneFixture()
        defer { partial.cleanup() }
        let attacker = "file://" + partial.scratch + "/attacker-" + partial.marker + "/x.git"
        _ = try PinPlain.run(["config", "remote.origin.url", attacker], in: partial.repo)
        _ = try PinPlain.run(["config", "remote.attacker.url", attacker], in: partial.repo)
        _ = try PinPlain.run(["config", "remote.attacker.promisor", "true"], in: partial.repo)
        let id = try pinRegisterForExistingRepository(root: partial.repo, address: partial.emptyURL)
        defer { HostGitOriginPinRegistry.shared.remove(projectID: id) }
        let pin = HostGitOriginPin(projectID: id, fetchURL: partial.emptyURL, source: .confirmed, confirmedOnDeviceID: "d")
        // The push needs blobs this clone does not have; the pin (an empty repository) cannot give them, so it fails: what
        // matters is where it asked.
        let result = try await GitRunner().run(HostGitOriginPinArguments.push(pin, source: "HEAD", branch: "chat"), in: partial.repo)
        let asked = result.stderr.contains(partial.marker) || result.stdout.contains(partial.marker)
        #expect(!asked, "git contacted the agent's address: \(result.stderr.prefix(300))")
        #expect(!FileManager.default.fileExists(atPath: partial.scratch + "/attacker-" + partial.marker))
    }

    /// S3 (measured with the real git of the host). WITHOUT a pin a governed partial clone reads nothing it lacks: lazy
    /// fetching is off, even where the USER's own file names a promisor remote that would serve the object (the user's files
    /// are honoured, D-4), so the same call fails with git's own error and contacts no address the repository wrote. Fails
    /// with `GIT_NO_LAZY_FETCH` not set without a pin (the call then succeeds through the user's promisor; proof row S3b).
    @Test(.timeLimit(.minutes(3))) func aPartialCloneWithoutAPinFetchesNothing() async throws {
        let partial = try PartialCloneFixture()
        defer { partial.cleanup() }
        let attacker = "file://" + partial.scratch + "/attacker-" + partial.marker + "/x.git"
        _ = try PinPlain.run(["config", "remote.origin.url", attacker], in: partial.repo)
        let global = NSTemporaryDirectory() + "/nucleic-tests-pin-lazy-gitconfig-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: global) }
        try Data("[remote \"origin\"]\n\turl = \(partial.originURL)\n\tpromisor = true\n".utf8).write(to: URL(fileURLWithPath: global))
        let withoutPin = try await NucleicCore.GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
            try await GitRunner().run(["diff", "--numstat", "HEAD~1", "--"], in: partial.repo)
        }
        #expect(!withoutPin.ok, "a missing object was read without a pin")
        let namedAttacker = withoutPin.stderr.contains(partial.marker)
        #expect(!namedAttacker, "the repository's address was contacted without a pin")
    }

    /// S3 and D-8 (measured with the real git of the host). A real partial clone WITH a pin still fetches a missing blob,
    /// from the PINNED address alone: the repository's own promisor (its `origin`, which no longer exists here) and the address
    /// an agent wrote cannot serve it, so only the promisor remote the runner supplies can. Fails with that remote not
    /// supplied (proof row S3c).
    @Test(.timeLimit(.minutes(3))) func aPartialCloneWithAPinFetchesFromThePinAlone() async throws {
        let partial = try PartialCloneFixture()
        defer { partial.cleanup() }
        let attacker = "file://" + partial.scratch + "/attacker-" + partial.marker + "/x.git"
        _ = try PinPlain.run(["config", "remote.origin.url", attacker], in: partial.repo)
        try FileManager.default.removeItem(atPath: partial.scratch + "/origin")
        let id = try pinRegisterForExistingRepository(root: partial.repo, address: partial.pinnedURL)
        defer { HostGitOriginPinRegistry.shared.remove(projectID: id) }
        let withPin = try await GitRunner().run(["diff", "--numstat", "HEAD~1", "--"], in: partial.repo)
        #expect(withPin.ok, "\(withPin.stderr.prefix(400))")
        #expect(withPin.stdout.contains("a.txt"))
        let named = withPin.stderr.contains(partial.marker)
        #expect(!named)
    }

    /// A1 (R2-1), the reviewer's scenario. In a governed partial clone an agent writes `extensions.partialclone` (a URL, or
    /// the NAME of a remote it defined with `remote.evil.url`) and the repository holds objects that exist nowhere the pin
    /// can reach. git reads that value as one more promisor remote, so a lazy fetch the pin cannot serve fell through to the
    /// agent's address. The profile never carries the value: with a pin, the app's push asks the pin and nowhere else
    /// (i, ii); without a pin it asks nothing (iii). The control (plain git on the same repository, trace written to a file)
    /// does contact the address, so the marker would show a contact. Fails with `isPartialCloneExtension` returning false
    /// (the value carried again; proof row A1).
    @Test(.timeLimit(.minutes(3))) func aRepositoryWrittenPartialCloneExtensionNeverNamesAFetchSource() async throws {
        for named in [false, true] {
            let partial = try PartialCloneFixture()
            defer { partial.cleanup() }
            let attacker = "file://" + partial.scratch + "/attacker-" + partial.marker + "/x.git"
            _ = try PinPlain.run(["config", "--remove-section", "remote.origin"], in: partial.repo)
            _ = try PinPlain.run(["config", "core.repositoryformatversion", "1"], in: partial.repo)
            if named {
                _ = try PinPlain.run(["config", "remote.evil.url", attacker], in: partial.repo)
                _ = try PinPlain.run(["config", "extensions.partialclone", "evil"], in: partial.repo)
            } else {
                _ = try PinPlain.run(["config", "extensions.partialclone", attacker], in: partial.repo)
            }
            // The control: plain git, reading the repository's own config, tries the agent's address.
            let trace = NSTemporaryDirectory() + "/nucleic-tests-pin-trace-" + UUID().uuidString
            defer { try? FileManager.default.removeItem(atPath: trace) }
            _ = try PinPlain.run(
                ["diff", "--numstat", "HEAD~1", "--"], in: partial.repo, extraEnvironment: ["GIT_TRACE": trace],
                allowFailure: true)
            let controlContacted = ((try? String(contentsOfFile: trace, encoding: .utf8)) ?? "").contains(partial.marker)
            #expect(controlContacted, "the control did not reach the agent's address: the test could not see a contact")

            // (iii) no pin: the app's call fetches from nowhere.
            let withoutPin = try await GitRunner().run(["diff", "--numstat", "HEAD~1", "--"], in: partial.repo)
            let namedWithoutPin = withoutPin.stderr.contains(partial.marker) || withoutPin.stdout.contains(partial.marker)
            #expect(!withoutPin.ok && !namedWithoutPin, "a call without a pin contacted the agent's address (named: \(named))")

            // (i) and (ii): with a pin whose repository cannot serve the objects, only the pin is asked.
            let id = try pinRegisterForExistingRepository(root: partial.repo, address: partial.emptyURL)
            defer { HostGitOriginPinRegistry.shared.remove(projectID: id) }
            let pin = HostGitOriginPin(projectID: id, fetchURL: partial.emptyURL, source: .confirmed, confirmedOnDeviceID: "d")
            let pushed = try await GitRunner().run(HostGitOriginPinArguments.push(pin, source: "HEAD", branch: "chat"), in: partial.repo)
            let asked = pushed.stderr.contains(partial.marker) || pushed.stdout.contains(partial.marker)
            #expect(!asked, "git contacted the agent's address (named: \(named)): \(pushed.stderr.prefix(300))")
            let read = try await GitRunner().run(["diff", "--numstat", "HEAD~1", "--"], in: partial.repo)
            let readAsked = read.stderr.contains(partial.marker) || read.stdout.contains(partial.marker)
            #expect(!readAsked, "a read contacted the agent's address (named: \(named))")
            #expect(!FileManager.default.fileExists(atPath: partial.scratch + "/attacker-" + partial.marker))
        }
    }

    /// S3. `remote get-url` through the profile never returns an address the repository wrote for a governed location
    /// (promisor or not), and nothing of an unpinned repository's `origin` reaches a network call: the profile shows no
    /// remote. Fails with the promisor exception back.
    @Test(.timeLimit(.minutes(2))) func theProfileNeverReturnsARepositoryWrittenAddress() async throws {
        let f = try await PinFixture.make()
        try f.agentSets("remote.origin.url", "https://agent.example.invalid/o/r.git")
        try f.agentSets("remote.origin.promisor", "true")
        try f.agentSets("extensions.partialclone", "origin")
        let result = try await GitRunner().run(["remote", "get-url", "origin"], in: f.repo.root)
        #expect(!result.ok && result.stdout.isEmpty, "the profile returned an address the repository wrote")
    }

    // MARK: S6 and F2

    /// F2. A project the pin governs that has no pin is matched by its repository's own `origin` read as data, so a seed that
    /// runs again (a runner's reboot) finds it instead of cloning a second one, and the address that was SENT becomes its
    /// pin (source `clone`); a project with a pin is matched by its pin only. Fails with the identity probe reading
    /// `remote get-url` again (proof row F2).
    @Test(.timeLimit(.minutes(2))) func aRunnerRebootDoesNotCloneASecondProject() async throws {
        let f = try await PinFixture.make()
        try f.agentSets("remote.origin.url", "https://u:\(fixMarker)@github.com/acme/repo.git")
        let (store, database) = try makeStore()
        store.meshSelfKind = .cloud   // a headless runner (nucleicd): the only process that adopts an address it was sent
        let project = try #require(await store.addProject(name: "Seeded", rootPath: f.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        let identity = try await TransferGitProbe().repoIdentity(rootPath: f.repo.root)
        #expect(identity.normalizedRemote == "github.com/acme/repo", "the identity went blank")

        let sent = "https://github.com/acme/repo.git"
        let first = await store.projectMatching(remote: sent)
        #expect(first?.id == project.id, "the seed did not match the existing project")
        let pin = try #require(try await database.remotePins(projectID: project.id).first)
        #expect(pin.fetchURL == sent && pin.source == .clone, "the SENT address is not the pin")
        let leaked = pin.fetchURL.contains(fixMarker)
        #expect(!leaked)
        // Again: still one project, the pin unchanged.
        let again = await store.projectMatching(remote: sent)
        #expect(again?.id == project.id)
        #expect(try await database.remotePins(projectID: project.id).count == 1)
        #expect(store.projects.count == 1)

        // A project WITH a pin is matched by its pin only: the repository's own origin does not match.
        try f.agentSets("remote.origin.url", "https://github.com/acme/other.git")
        #expect(await store.projectMatching(remote: "https://github.com/acme/other.git") == nil,
                "a project with a pin was matched through the repository's origin")
        #expect(await store.projectMatching(remote: sent)?.id == project.id)
    }

    /// F2 and F12. A paired device's request that matches an unpinned project records the address it SENT as a `peer` pin
    /// with the sender's device id, only when the project has none. Fails with the sender id not threaded through
    /// `createProject(_:from:)` (proof row F12).
    @Test(.timeLimit(.minutes(2))) func aPeerRequestRecordsThePeersAddressAndDevice() async throws {
        let f = try await PinFixture.make()
        try f.agentSets("remote.origin.url", "https://github.com/acme/repo.git")
        let (store, database) = try makeStore()
        store.meshSelfKind = .cloud   // adoption is for a headless runner only (A2); a Mac never adopts (OriginPinSecondFixTests)
        let project = try #require(await store.addProject(name: "Peer", rootPath: f.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        let request = WireCreateProjectRequest(gitURL: "ssh://git@github.com/acme/repo.git", requestID: "r1")
        let created = try await store.createProject(request, senderDeviceID: "device-b")
        #expect(created.projectID == project.id)
        let pin = try #require(try await database.remotePins(projectID: project.id).first)
        #expect(pin.source == .peer && pin.sourceDeviceID == "device-b")
        #expect(pin.fetchURL == "ssh://git@github.com/acme/repo.git", "the repository's address was recorded, not the sender's")
        #expect(store.originPinSourceDeviceName(pin) == nil, "an unknown device must not get a name")
    }

    // MARK: F3

    /// F3. Saving a pin forgets the GitHub identity (a cached "not GitHub" answer included), so the panel follows the pin at
    /// once; Publish to GitHub is offered and runs only without a pin and with no GitHub remote in the repository's own data:
    /// with a pin the call refuses (M113, pointing to Change…) and creates nothing. Fails with the `forget` call removed from
    /// the pin's save path (proof row F3).
    @Test(.timeLimit(.minutes(2))) func savingAPinFollowsTheGitHubStateAndPublishIsRefused() async throws {
        let f = try await PinFixture.make()
        let recorder = GitHubServiceTests.Recorder()
        let transport = GitHubServiceTests.transport(recorder) { _ in GitHubServiceTests.Reply(status: 201, body: GitHubServiceTests.repoJSON) }
        let service = GitHubService(
            client: GitHubAPIClient(tokenProvider: { "gho_test" }, transport: transport, now: { fixNow }, sleep: { _ in }),
            remoteResolver: GitHubService.liveRemoteResolver, now: { fixNow })
        let (store, _) = try makeStore(githubService: service)
        let project = try #require(await store.addProject(name: "Gh", rootPath: f.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        // No pin, no remote: not GitHub (cached), and Publish is offered.
        #expect(await service.hasGitHubOrigin(root: f.repo.root) == false)
        #expect(await store.githubHasOrigin(root: f.repo.root) == false, "Publish to GitHub is not offered for a bare project")
        // The agent writes a GitHub origin: the project already has one as far as its data shows, so Publish is not offered.
        try f.agentSets("remote.origin.url", "https://github.com/acme/widgets.git")
        #expect(await store.githubHasOrigin(root: f.repo.root), "Publish is offered for a project whose data shows GitHub")
        #expect(await service.hasGitHubOrigin(root: f.repo.root) == false, "the panel followed an address nobody confirmed")
        // The user confirms it: the cached answer is forgotten and the panel follows the pin.
        #expect(await store.confirmOriginPin(projectID: project.id, address: "https://github.com/acme/widgets.git", lfsOffer: nil))
        #expect(await service.hasGitHubOrigin(root: f.repo.root), "the cached 'not GitHub' answer outlived the pin")
        // With a pin, Publish refuses.
        let published = await store.githubPublishProject(root: f.repo.root, name: "widgets", isPrivate: true)
        #expect(published == nil)
        #expect(store.lastError == HostGitNoticeTexts.pinPublishRefused)
        #expect(!recorder.all.contains { $0.contains("/user/repos") }, "a repository was created for a project that has a pin")
    }

    // MARK: F6, F7, F10, F12

    /// F6. The resuscitation fallback of a governed project without a pin posts the banner (action `restore`); a session's
    /// tunnel host does the same once per project (action `tunnel`), through the handler the store installs. Fails with the
    /// post deleted from `restoreFromRemote`'s closure or from `cloudflaredSSHHost`.
    @Test(.timeLimit(.minutes(2))) func theRestoreAndTheTunnelPostTheBanner() async throws {
        let f = try await PinFixture.make()
        let (store, _) = try makeStore()
        let project = try #require(await store.addProject(name: "Banner", rootPath: f.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        await store.noteRestoreNeedsPin(root: f.repo.root)
        #expect(store.originPinNotices[project.id] == .restore)
        let restored = try await AppStore.restoreBranchFromRemote(
            root: URL(fileURLWithPath: f.repo.root), branch: "chat", worktree: URL(fileURLWithPath: f.repo.container + "/wt"),
            defaultBranch: "main")
        #expect(restored == nil, "a branch was restored from nowhere")

        store.originPinNotices[project.id] = nil
        await store.reloadOriginPins()   // installs the handler
        HostGitOriginPinRegistry.shared.notifyRequiredOnce(HostGitOriginPinRequired(projectID: project.id, action: .tunnel))
        for _ in 0..<50 where store.originPinNotices[project.id] == nil { try await Task.sleep(for: .milliseconds(50)) }
        #expect(store.originPinNotices[project.id] == .tunnel)
        // Once: a second post of the same does not come back after the user cleared it.
        store.originPinNotices[project.id] = nil
        HostGitOriginPinRegistry.shared.notifyRequiredOnce(HostGitOriginPinRequired(projectID: project.id, action: .tunnel))
        try await Task.sleep(for: .milliseconds(200))
        #expect(store.originPinNotices[project.id] == nil, "the tunnel's banner was posted twice")
        // A project that is not governed has no banner row after a reload.
        store.originPinNotices[project.id] = .push
        await HostGitOriginPinRules.$testIgnoresThePin.withValue(true) { await store.reloadOriginPins() }
        #expect(store.originPinNotices[project.id] == nil, "a banner row of a project that is not governed stayed")
    }

    /// F7 and F12. Confirming a pin clears the project's banner and runs the held-back ship check again for the chats that
    /// were waiting (the held-back set is consumed); an unrelated `lastError` is left alone and the sheet's own message is
    /// the only one it takes. Fails with the re-run deleted from `confirmOriginPin` (the held-back set stays), or with
    /// `lastError` cleared unconditionally (proof rows F7, F12).
    @Test(.timeLimit(.minutes(2))) func confirmingReRunsTheHeldBackShipsAndLeavesOtherMessagesAlone() async throws {
        let f = try await PinFixture.make()
        let (store, _) = try makeStore()
        let project = try #require(await store.addProject(name: "Held", rootPath: f.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        store.originPinNotices[project.id] = .push
        store.originPinHeldBack[project.id] = [SessionID(rawValue: "held-1"), SessionID(rawValue: "held-2")]
        store.lastError = "an unrelated message"
        let revision = store.originPinRevision
        #expect(await store.confirmOriginPin(projectID: project.id, address: "https://github.com/o/r.git", lfsOffer: nil))
        #expect(store.originPinNotices[project.id] == nil)
        #expect(store.originPinHeldBack[project.id] == nil, "the held-back ships were not run again")
        #expect(store.lastError == "an unrelated message", "an unrelated message was cleared")
        #expect(store.originPinRevision > revision, "the card is not told")
        #expect(store.takeOriginPinMessage() == nil)
        // The sheet's own refusal is taken and nothing else.
        #expect(await store.confirmOriginPin(projectID: project.id, address: "/a/folder", lfsOffer: nil) == false)
        #expect(store.takeOriginPinMessage() == HostGitNoticeTexts.pinProblem(.localPath))
        #expect(store.lastError == nil, "the sheet took its own message off the bubble")
    }

    /// F10. A pin recorded without the sheet keeps no LFS address; the card learns that `.lfsconfig` names one. Fails with
    /// `lfsConfigNamesServer` answering false.
    @Test(.timeLimit(.minutes(2))) func theCardLearnsThatLFSConfigNamesAServer() async throws {
        let f = try await PinFixture.make()
        let (store, _) = try makeStore()
        let project = try #require(await store.addProject(name: "Card", rootPath: f.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        #expect(!store.lfsConfigNamesServer(for: project))
        try lfsConfig(f, "[lfs]\n\turl = https://lfs.example.invalid/team/r.git/info/lfs\n")
        #expect(store.lfsConfigNamesServer(for: project))
        #expect(await store.confirmOriginPin(projectID: project.id, address: "https://github.com/o/r.git", lfsOffer: nil))
        #expect(store.originPin(for: project)?.lfsURL == nil)
    }

    // MARK: S7, F8, S8, S9

    /// S7. With `push.followTags` in the repository's own config and an annotated tag an agent made, the app's pinned push does
    /// not carry the tag to the pinned remote; plain git (the control) does. Fails with `--no-follow-tags` removed from the
    /// argv (proof row S7).
    @Test(.timeLimit(.minutes(2))) func aPinnedPushPublishesNoTag() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        try f.agentSets("push.followTags", "true")
        let pin = f.pin()
        try f.register(pin)
        let manager = GitWorktreeManager(now: { fixNow })
        let wt = try await manager.create(for: SessionID(rawValue: "s1"), in: f.repo.project(), base: "main", slug: "tagged")
        try f.repo.write("tagged.txt", "t\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "work"))
        _ = try PinPlain.run(["tag", "-a", "v9.9", "-m", "agent", "HEAD"], in: wt.path)
        // The control: plain git with the same config publishes the tag.
        _ = try PinPlain.run(["push", f.evilURL, "HEAD:refs/heads/control"], in: wt.path)
        #expect(try f.refs(of: f.evil).contains("refs/tags/v9.9"), "control did not push the tag: the fact is not as measured")
        guard case .pushed = try await manager.push(wt, pin: pin) else {
            Issue.record("expected pushed")
            return
        }
        let refs = try f.refs(of: f.good)
        #expect(refs == ["refs/heads/\(wt.branch)"], "the pinned remote received more than the branch: \(refs)")
    }

    /// F8. "Pushed at the pin" is the app's own record (`refs/nucleic/pin-pushed/<branch>`): a `refs/remotes/origin/<branch>`
    /// an agent (or the repository's own `origin`) sets to HEAD does not make a branch look pushed; a branch pushed before
    /// this change (no record) asks the pin once and records the answer; a pinned fetch writes the record. Fails with the
    /// comparison reading `refs/remotes/<name>/<branch>` again (proof row F8).
    @Test(.timeLimit(.minutes(2))) func theAppsOwnRecordDecidesWhatIsPushed() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        let pin = f.pin()
        try f.register(pin)
        let manager = GitWorktreeManager(now: { fixNow })
        let wt = try await manager.create(for: SessionID(rawValue: "s1"), in: f.repo.project(), base: "main", slug: "rec")
        try f.repo.write("rec.txt", "r\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "work"))
        let head = try f.resolve("HEAD", in: wt.path) ?? ""
        // The repository's own origin (or an agent) says it is pushed: it is not.
        _ = try PinPlain.run(["update-ref", "refs/remotes/origin/\(wt.branch)", head], in: f.repo.root)
        #expect(try await manager.hasUnpushedWork(wt, pin: pin), "the shared remote-tracking ref made the branch look pushed")
        #expect(try f.resolve("refs/nucleic/pin-pushed/\(wt.branch)", in: f.repo.root) == nil)

        // A branch pushed before this change: the pin has it, the app's record does not exist yet.
        _ = try PinPlain.run(["push", f.goodURL, "HEAD:refs/heads/\(wt.branch)"], in: wt.path)
        // A manager of its own: the first one remembers that it already asked the pin about this tip (B5).
        #expect(try await GitWorktreeManager(now: { fixNow }).hasUnpushedWork(wt, pin: pin) == false, "the pin's answer was not asked")
        #expect(try f.resolve("refs/nucleic/pin-pushed/\(wt.branch)", in: f.repo.root) == head, "the answer was not recorded")

        // A pinned fetch writes the record for every branch of the pin.
        _ = try PinPlain.run(["update-ref", "-d", "refs/nucleic/pin-pushed/\(wt.branch)"], in: f.repo.root)
        try await GitRemoteManager().fetch(pin: pin, in: f.repo.root)
        #expect(try f.resolve("refs/nucleic/pin-pushed/\(wt.branch)", in: f.repo.root) == head, "the fetch did not write the record")
    }

    /// S8. A pin the database holds that fails the rules again counts as none (fail closed), and one with an uppercase
    /// scheme is read back lower-cased. Fails with the store returning the rows as they are (proof row S8).
    @Test(.timeLimit(.minutes(2))) func aStoredPinThatFailsTheRulesIsNone() async throws {
        let f = try await PinFixture.make()
        let (store, database) = try makeStore()
        let project = try #require(await store.addProject(name: "Stored", rootPath: f.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        func stored(_ address: String) -> HostGitOriginPin {
            HostGitOriginPin(projectID: project.id, fetchURL: address, source: .confirmed, confirmedOnDeviceID: "d")
        }
        try await database.saveRemotePin(stored("https://u:\(fixMarker)@example.invalid/o/r.git"))
        #expect(try await database.remotePins(projectID: project.id).isEmpty, "a stored pin with a password counted")
        await store.reloadOriginPins()
        #expect(store.originPin(for: project) == nil)
        try await database.saveRemotePin(stored("HTTPS://example.invalid/o/r.git"))
        #expect(try await database.remotePins(projectID: project.id).first?.fetchURL == "https://example.invalid/o/r.git")
        await store.reloadOriginPins()
        #expect(store.originPin(for: project)?.fetchURL == "https://example.invalid/o/r.git")
    }

    /// S9. A project that stops being governed keeps its stored row: the pin is not applied while the project is not governed
    /// (the repository's own `origin` is then the user's) and applies again when it becomes governed. Fails with the row
    /// deleted when the project is not governed.
    @Test(.timeLimit(.minutes(2))) func aProjectThatStopsBeingGovernedKeepsItsRow() async throws {
        let f = try await PinFixture.make()
        let (store, database) = try makeStore()
        let project = try #require(await store.addProject(name: "Moves", rootPath: f.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        #expect(await store.confirmOriginPin(projectID: project.id, address: "https://github.com/o/r.git", lfsOffer: nil))
        #expect(try HostGitOriginPinRules.requiredPin(for: project)?.fetchURL == "https://github.com/o/r.git")
        try await HostGitOriginPinRules.$testIgnoresThePin.withValue(true) {
            #expect(!store.originPinApplies(to: project))
            let applied = try HostGitOriginPinRules.requiredPin(for: project)
            #expect(applied == nil, "the pin was applied to a project it does not govern")
            await store.reloadOriginPins()
        }
        #expect(try await database.remotePins(projectID: project.id).count == 1, "the row did not survive")
        await store.reloadOriginPins()
        #expect(try HostGitOriginPinRules.requiredPin(for: project)?.fetchURL == "https://github.com/o/r.git", "the pin did not apply again")
    }

    // MARK: F1, T2

    /// T2 and F1. The chat's "Open Pull Request" of a governed project with a GitHub-shaped pin pushes to the pin, asks the
    /// GitHub client for the repository from the pin (an API call to `/repos/<owner>/<name>/pulls`), and without a pin opens
    /// the sheet request and pushes nothing. Fails with `openPullRequest(for:)` passing no pin (proof row F1).
    @Test(.timeLimit(.minutes(3))) func theChatsPullRequestGoesToThePinAndWithoutOneAsksFirst() async throws {
        let host = try await PinFixture.make()
        let global = NSTemporaryDirectory() + "/nucleic-tests-pin-pr-gitconfig-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: global) }
        // The user's own rule sends the pin's GitHub address to the local bare repository (nothing reaches the network).
        try Data("[url \"\(host.goodURL)\"]\n\tinsteadOf = https://github.com/acme/widgets.git\n".utf8)
            .write(to: URL(fileURLWithPath: global))
        GitHubCredentialStore.saveToken("gho_test_pin_pr")
        defer { GitHubCredentialStore.deleteToken() }
        let recorder = GitHubServiceTests.Recorder()
        let prJSON = """
            {"number":7,"id":700,"title":"t","body":"b","state":"open","draft":false,"merged":false,"mergeable":true,\
            "mergeable_state":"clean","html_url":"https://github.com/acme/widgets/pull/7","additions":1,"deletions":0,\
            "changed_files":1,"created_at":"2026-08-01T10:00:00Z","updated_at":"2026-08-02T11:30:00Z",\
            "user":{"login":"u","id":1,"avatar_url":"https://a/x"},\
            "head":{"ref":"x","sha":"h","label":"acme:x"},"base":{"ref":"main","sha":"b","label":"acme:main"}}
            """
        let client = GitHubAPIClient(
            tokenProvider: { "gho_test_pin_pr" }, transport: GitHubServiceTests.transport(recorder) { _ in
                GitHubServiceTests.Reply(status: 201, body: prJSON)
            }, now: { fixNow }, sleep: { _ in })
        let worktrees = PinPullRequestWorktrees(inner: GitWorktreeManager(now: { fixNow }), client: client)
        try await NucleicCore.GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
            let (store, database) = try makeStore(worktrees: worktrees)
            let project = try #require(await store.addProject(name: "Chat PR", rootPath: host.repo.root, defaultBranch: "main"))
            defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
            let sessionID = try await store.createSession(in: project, title: "PR chat", base: GitRef("main"))
            let path = try #require(await store.sessions(for: project.id).first { $0.id == sessionID }?.worktreePath)
            try host.repo.write("pr.txt", "p\n", in: path)
            _ = try PinPlain.run(["add", "-A"], in: path)
            _ = try PinPlain.run(["commit", "-q", "-m", "pr work"], in: path)

            // Without a pin: the sheet request appears and nothing is pushed or asked.
            let none = await store.openPullRequest(for: sessionID, title: "t", body: "b", base: "main")
            #expect(none == nil)
            #expect(store.originPinRequest?.projectID == project.id && store.originPinRequest?.action == .pullRequest)
            #expect(try host.refs(of: host.good).isEmpty, "something was pushed without a pin")
            #expect(recorder.all.isEmpty, "GitHub was asked without a pin")
            #expect(await worktrees.pins.isEmpty, "the manager was called without a pin")

            // With the pin: it goes to the pin and the client is asked about the pin's repository.
            #expect(await store.confirmOriginPin(
                projectID: project.id, address: "https://github.com/acme/widgets.git", lfsOffer: nil))
            let opened = await store.openPullRequest(for: sessionID, title: "t", body: "b", base: "main")
            #expect(opened?.number == 7, "\(store.lastError ?? "")")
            let calls = await worktrees.pins
            #expect(calls.count == 1 && calls.first??.fetchURL == "https://github.com/acme/widgets.git", "the manager did not get the pin")
            #expect(recorder.all.contains { $0.contains("/repos/acme/widgets/pulls") }, "the client was not asked about the pin's repository")
            #expect(try host.refs(of: host.good).contains { $0.hasPrefix("refs/heads/") }, "the push did not reach the pin")
            _ = database
        }
    }
}

// MARK: - Fixtures

/// A real partial clone inside the control base: `origin` (a repository with two commits that allows filters), `pinned.git` (a
/// bare copy of it that allows filters too, the address the pin names), `empty.git` (a bare repository with nothing) and the
/// clone `repo` made with `--filter=blob:none`, whose `HEAD~1` blob is missing.
private struct PartialCloneFixture {
    let scratch: String
    let repo: String
    let marker = "pin-marker-" + UUID().uuidString.prefix(8).lowercased()
    var originURL: String { "file://" + scratch + "/origin" }
    var pinnedURL: String { "file://" + scratch + "/pinned.git" }
    var emptyURL: String { "file://" + scratch + "/empty.git" }

    init() throws {
        TestProcessGuards.install()
        let base = ProjectCloner.controlBase + "/nucleic-tests-pin-lazy-" + UUID().uuidString
        scratch = base
        let origin = base + "/origin"
        try FileManager.default.createDirectory(atPath: origin, withIntermediateDirectories: true)
        _ = try PinPlain.run(["init", "-q", "-b", "main"], in: origin)
        _ = try PinPlain.run(["config", "uploadpack.allowFilter", "true"], in: origin)
        _ = try PinPlain.run(["config", "uploadpack.allowAnySHA1InWant", "true"], in: origin)
        try Data("one\n".utf8).write(to: URL(fileURLWithPath: origin + "/a.txt"))
        _ = try PinPlain.run(["add", "a.txt"], in: origin)
        _ = try PinPlain.run(["commit", "-q", "-m", "one"], in: origin)
        try Data("two\n".utf8).write(to: URL(fileURLWithPath: origin + "/a.txt"))
        _ = try PinPlain.run(["commit", "-q", "-am", "two"], in: origin)
        let pinned = base + "/pinned.git"
        _ = try PinPlain.run(["clone", "-q", "--bare", "--no-local", "file://" + origin, pinned], in: base)
        _ = try PinPlain.run(["config", "uploadpack.allowFilter", "true"], in: pinned)
        _ = try PinPlain.run(["config", "uploadpack.allowAnySHA1InWant", "true"], in: pinned)
        let empty = base + "/empty.git"
        try FileManager.default.createDirectory(atPath: empty, withIntermediateDirectories: true)
        _ = try PinPlain.run(["init", "-q", "--bare", "-b", "main"], in: empty)
        _ = try PinPlain.run(["config", "uploadpack.allowFilter", "true"], in: empty)
        repo = base + "/repo"
        _ = try PinPlain.run(["clone", "-q", "--filter=blob:none", "--no-local", "file://" + origin, repo], in: base)
    }

    func cleanup() { try? FileManager.default.removeItem(atPath: scratch) }
}

/// A `WorktreeManaging` that forwards everything to a real manager, except that its pull request is opened with the client the
/// test supplies (the app passes none), and records the pin each call carried.
private final class PinPullRequestWorktrees: WorktreeManaging, @unchecked Sendable {
    private let inner: GitWorktreeManager
    private let client: GitHubAPIClient
    private let lock = NSLock()
    private var recorded: [HostGitOriginPin?] = []

    init(inner: GitWorktreeManager, client: GitHubAPIClient) {
        self.inner = inner
        self.client = client
    }

    var pins: [HostGitOriginPin?] {
        get async { lock.withLock { recorded } }
    }

    func openPullRequest(
        _ worktree: Worktree, draft: PullRequestDraft, githubClient: GitHubAPIClient?, pin: HostGitOriginPin?
    ) async throws -> OpenedPullRequest {
        lock.withLock { recorded.append(pin) }
        return try await inner.openPullRequest(worktree, draft: draft, githubClient: client, pin: pin)
    }

    func create(for session: SessionID, in project: Project, base: GitRef, slug: String, baseSHA: String?) async throws -> Worktree {
        try await inner.create(for: session, in: project, base: base, slug: slug, baseSHA: baseSHA)
    }
    func status(of worktree: Worktree) async throws -> WorktreeStatus { try await inner.status(of: worktree) }
    func diff(of worktree: Worktree, _ options: DiffOptions) async throws -> Diff { try await inner.diff(of: worktree, options) }
    func unmergedFiles(of worktree: Worktree, into target: GitRef) async throws -> [String] {
        try await inner.unmergedFiles(of: worktree, into: target)
    }
    func shippableFiles(of worktree: Worktree, into target: GitRef) async throws -> [String] {
        try await inner.shippableFiles(of: worktree, into: target)
    }
    func blobSHAs(of worktree: Worktree, ref: GitRef, paths: [String]) async throws -> [String: String] {
        try await inner.blobSHAs(of: worktree, ref: ref, paths: paths)
    }
    func operationInProgress(of worktree: Worktree) async throws -> String? { try await inner.operationInProgress(of: worktree) }
    func updateFromParent(_ worktree: Worktree, parentRef: GitRef, requestedFiles: [String]) async throws -> ParentUpdate {
        try await inner.updateFromParent(worktree, parentRef: parentRef, requestedFiles: requestedFiles)
    }
    func finalize(_ worktree: Worktree, commit: CommitOption, onCommit: (@Sendable () async -> Void)?) async throws {
        try await inner.finalize(worktree, commit: commit, onCommit: onCommit)
    }
    func finalizeForShip(
        _ worktree: Worktree, against target: GitRef, message: String, onCommit: (@Sendable () async -> Void)?
    ) async throws -> [String] {
        try await inner.finalizeForShip(worktree, against: target, message: message, onCommit: onCommit)
    }
    func integrate(
        _ worktree: Worktree, in project: Project, into target: GitRef, strategy: IntegrationStrategy, message: String?,
        onStash: (@Sendable () async -> Void)?, onSync: (@Sendable () async -> Void)?, onSigned: (@Sendable (String) async -> Void)?
    ) async throws -> IntegrationResult {
        try await inner.integrate(
            worktree, in: project, into: target, strategy: strategy, message: message, onStash: onStash, onSync: onSync,
            onSigned: onSigned)
    }
    func push(_ worktree: Worktree, pin: HostGitOriginPin?) async throws -> PushOutcome { try await inner.push(worktree, pin: pin) }
    func hasUnpushedWork(_ worktree: Worktree, pin: HostGitOriginPin?) async throws -> Bool {
        try await inner.hasUnpushedWork(worktree, pin: pin)
    }
    func discard(_ worktree: Worktree, in project: Project, force: Bool) async throws {
        try await inner.discard(worktree, in: project, force: force)
    }
    func reconcile(_ project: Project, expected: [Worktree]) async throws -> [Orphan] {
        try await inner.reconcile(project, expected: expected)
    }
    func cleanBuildArtifacts(in worktree: Worktree) async throws { try await inner.cleanBuildArtifacts(in: worktree) }
    func reclaim(_ worktree: Worktree, in project: Project, deletingBranch: Bool) async throws {
        try await inner.reclaim(worktree, in: project, deletingBranch: deletingBranch)
    }
    func restore(_ worktree: Worktree, in project: Project) async throws -> RestoreOutcome {
        try await inner.restore(worktree, in: project)
    }
    func createTransferBundle(_ worktree: Worktree, in project: Project, haveSHAs: [String], to url: URL) async throws {
        try await inner.createTransferBundle(worktree, in: project, haveSHAs: haveSHAs, to: url)
    }
    func createFromTransfer(
        bundle: URL, branch: String, baseSHA: String, destPath: String, in project: Project
    ) async throws -> Worktree {
        try await inner.createFromTransfer(bundle: bundle, branch: branch, baseSHA: baseSHA, destPath: destPath, in: project)
    }
    func discardAfterTransfer(_ worktree: Worktree, in project: Project) async throws {
        try await inner.discardAfterTransfer(worktree, in: project)
    }
    func presentSHAs(_ shas: [String], in project: Project) async throws -> [String] {
        try await inner.presentSHAs(shas, in: project)
    }
    func branchExists(_ name: String, in project: Project) async throws -> Bool { try await inner.branchExists(name, in: project) }
}

#endif
