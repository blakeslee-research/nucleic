import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaRuntime
import Testing

@testable import NucleicCore

// H3 landing 1b, the origin pin (plan section 4, proof rows R12 to R20): every call site of the app's own network git goes
// to the pin, never to what the repository says; without a pin nothing runs and the user is asked; an exempt project keeps
// today's behaviour. Real git, real bare repositories (`file://` addresses of the fixture, inside
// `HostGitOriginPinRules.$testAllowsFileURLs`), projects made by `GitTestRepo(controlled: true)` (not exempt) or
// `GitTestRepo()` (exempt). No test reaches the network; a pull request is never opened (a pin on a host that is not GitHub
// stops `openPullRequest` before its push, and that is what the test asserts).

#if DEBUG && !os(Windows)

private let callSiteNow = Date(timeIntervalSince1970: 1_700_000_000)

@MainActor
@Suite("Origin pin: the call sites", .serialized, .hostGitTestTrust, .localGitTransport, .isolatedContainerSettings)
struct OriginPinCallSiteTests {
    init() {
        TestProcessGuards.install()
    }

    private func manager() -> GitWorktreeManager { GitWorktreeManager(now: { callSiteNow }) }

    private func makeStore(path: String? = nil, folder: String? = nil) throws -> (store: AppStore, database: GRDBMetadataStore) {
        let database = try GRDBMetadataStore(path: path)
        let store = AppStore(
            database: database, worktrees: GitWorktreeManager(now: { callSiteNow }),
            transcriptsDir: URL(fileURLWithPath: (folder ?? NSTemporaryDirectory()) + "/nucleic-tests-pin-sessions", isDirectory: true),
            now: { callSiteNow }
        ) { _ in ScriptedBackend { _, _ in } }
        return (store, database)
    }

    private func headOf(_ path: String) throws -> String {
        try PinPlain.run(["rev-parse", "HEAD"], in: path).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// R12 and R13. A ship push of a project that is not exempt goes to the pin, not to the repository's own `origin` (an
    /// agent's address): the ref lands in `good.git` and `evil.git` stays empty; no `branch.*` key is written into the
    /// repository (the accepted loss: no upstream), and the app's own record `refs/nucleic/pin-pushed/<branch>` is written (never `refs/remotes/<name>/…`, which the repository's own remotes write); a
    /// second push with nothing new is `upToDate`. Fails with the pinned branch of `WorktreeManager.push` building the old
    /// by-name argv (proof row R12: the runner refuses it) or with its `update-ref` call deleted (R13: no tracking ref).
    @Test(.timeLimit(.minutes(2))) func aShipPushGoesToThePinNotToTheRepositoryOrigin() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        _ = try PinPlain.run(["remote", "add", "origin", f.evilURL], in: f.repo.root)
        let pin = f.pin()
        try f.register(pin)
        let manager = manager()
        let wt = try await manager.create(for: SessionID(rawValue: "s1"), in: f.repo.project(), base: "main", slug: "alpha")
        try f.repo.write("alpha.txt", "a\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "work"))
        let head = try headOf(wt.path)

        let outcome = try await manager.push(wt, pin: pin)
        guard case .pushed(let remote, let branch, let commit) = outcome else {
            Issue.record("expected pushed, got \(outcome)")
            return
        }
        #expect(remote == "origin" && branch == wt.branch && commit == head)
        #expect(try f.refs(of: f.good) == ["refs/heads/\(wt.branch)"], "the push did not land in the pinned repository")
        #expect(try f.refs(of: f.evil).isEmpty, "the push went to the repository's own origin")
        #expect(try f.resolve("refs/heads/\(wt.branch)", in: f.good) == head)

        // R13: no upstream is written (the accepted loss) and the tracking ref is.
        let branchKeys = try PinPlain.run(["config", "--get-regexp", "^branch\\."], in: f.repo.root, allowFailure: true).stdout
        #expect(branchKeys.isEmpty, "a branch key was written into the repository")
        #expect(try f.resolve("refs/nucleic/pin-pushed/\(wt.branch)", in: f.repo.root) == head, "the pushed record was not written")
        #expect(try f.resolve("refs/remotes/origin/\(wt.branch)", in: f.repo.root) == nil, "the shared remote-tracking ref was written")

        guard case .upToDate = try await manager.push(wt, pin: pin) else {
            Issue.record("expected upToDate on a re-push with no new work")
            return
        }
    }

    /// R14. `hasUnpushedWork` of a pinned project compares with the tracking ref the app wrote, else with `baseSHA`;
    /// uncommitted work counts. Fails with the tracking-ref `update-ref` deleted from `push` (R13: the answer stays true
    /// after the push) or the comparison read from `branch.*` keys.
    @Test(.timeLimit(.minutes(2))) func hasUnpushedWorkComparesWithTheTrackingRef() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        let pin = f.pin()
        try f.register(pin)
        let manager = manager()
        let wt = try await manager.create(for: SessionID(rawValue: "s1"), in: f.repo.project(), base: "main", slug: "alpha")
        #expect(try await manager.hasUnpushedWork(wt, pin: pin) == false, "a fresh branch has nothing to push")
        try f.repo.write("alpha.txt", "a\n", in: wt.path)
        #expect(try await manager.hasUnpushedWork(wt, pin: pin), "uncommitted work counts")
        try await manager.finalize(wt, commit: .auto(message: "work"))
        #expect(try await manager.hasUnpushedWork(wt, pin: pin), "an unpublished commit counts")
        _ = try await manager.push(wt, pin: pin)
        #expect(try await manager.hasUnpushedWork(wt, pin: pin) == false, "published work is not unpushed")
        try f.repo.write("beta.txt", "b\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "more"))
        #expect(try await manager.hasUnpushedWork(wt, pin: pin), "a commit after the push counts")
    }

    /// R15. A project that is not exempt and has no pin: the rule says so (`HostGitOriginPinRequired`, the push's action),
    /// `pushUpstream` throws it BEFORE its commit step (nothing is committed, nothing is spawned for the network), and an
    /// automatic action leaves the banner state while a manual one opens the sheet. Fails with `requiredPin` returning nil
    /// instead of throwing (proof row R15).
    @Test(.timeLimit(.minutes(2))) func withoutAPinNothingIsPushedAndTheUserIsAsked() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        let project = f.repo.project()
        #expect(throws: HostGitOriginPinRequired.self) { _ = try HostGitOriginPinRules.requiredPin(for: project) }

        let manager = manager()
        let wt = try await manager.create(for: SessionID(rawValue: "s1"), in: project, base: "main", slug: "alpha")
        try f.repo.write("alpha.txt", "a\n", in: wt.path)
        let headBefore = try headOf(wt.path)
        let spawned = PinSpawned()
        let record: @Sendable ([String]) -> Void = { spawned.add($0) }
        let controller = try pinController(manager: manager, project: project, worktree: wt)
        var thrown: HostGitOriginPinRequired?
        do {
            _ = try await NucleicCore.GitRunner.HostGitTestHooks.$spawnedArguments.withValue(record) {
                try await controller.pushUpstream()
            }
        } catch let required as HostGitOriginPinRequired {
            thrown = required
        }
        #expect(thrown?.action == .push)
        #expect(thrown?.projectID == project.id)
        #expect(try headOf(wt.path) == headBefore, "a commit was made for a push that could not run")
        #expect(spawned.spawns(verb: "commit").isEmpty && spawned.spawns(verb: "push").isEmpty && spawned.spawns(verb: "ls-remote").isEmpty)
        #expect(try f.refs(of: f.good).isEmpty && f.refs(of: f.evil).isEmpty)
        // The unpushed-work gate treats a missing pin as unknown (it throws; the caller's fail-open path decides).
        await #expect(throws: HostGitOriginPinRequired.self) { _ = try await controller.hasUnpushedWork() }

        // The banner and the sheet.
        let (store, _) = try makeStore()
        let added = try #require(await store.addProject(name: "Needs a pin", rootPath: f.repo.root, defaultBranch: "main"))
        let required = HostGitOriginPinRequired(projectID: added.id, action: .push)
        await store.noteOriginPinRequired(required, manual: false)
        #expect(store.originPinNotices[added.id] == .push)
        #expect(store.originPinRequest == nil, "an automatic action opened the sheet")
        await store.noteOriginPinRequired(HostGitOriginPinRequired(projectID: added.id, action: .fetch), manual: true)
        #expect(store.originPinRequest?.projectID == added.id)
        #expect(store.originPinRequest?.action == .fetch)
        #expect(store.lastError == HostGitNoticeTexts.pinRequired(project: "Needs a pin", action: .fetch))
        // Confirming clears both.
        let confirmed = await HostGitOriginPinRules.$testAllowsFileURLs.withValue(true) {
            await store.confirmOriginPin(projectID: added.id, address: f.goodURL, lfsOffer: nil)
        }
        #expect(confirmed)
        #expect(store.originPinNotices[added.id] == nil && store.originPinRequest == nil)
        #expect(store.originPin(for: added)?.source == .confirmed)
        HostGitOriginPinRegistry.shared.remove(projectID: added.id)
    }

    /// R16. A repository address an agent changes AFTER the pin never changes the pin: the next push still lands in
    /// `good.git`, the card's proposal shows the new address as the one to confirm (the password-free suggestion), and the
    /// stored pin is unchanged. Fails with `originPinProposal` saving the proposal as the pin (proof row R16).
    @Test(.timeLimit(.minutes(2))) func aChangedRepositoryAddressNeverChangesThePin() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        let (store, database) = try makeStore()
        let project = try #require(await store.addProject(name: "Pinned", rootPath: f.repo.root, defaultBranch: "main"))
        let saved = await HostGitOriginPinRules.$testAllowsFileURLs.withValue(true) {
            await store.confirmOriginPin(projectID: project.id, address: f.goodURL, lfsOffer: nil)
        }
        #expect(saved)
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        let pin = try #require(store.originPin(for: project))
        // The agent repoints `origin` (and adds a second address under the pin's own name for good measure).
        _ = try PinPlain.run(["remote", "add", "origin", "https://evil.example.invalid/o/r.git"], in: f.repo.root)
        try f.agentSets("remote.\(f.goodURL).url", f.evilURL)

        let manager = manager()
        let wt = try await manager.create(for: SessionID(rawValue: "s1"), in: project, base: "main", slug: "alpha")
        try f.repo.write("alpha.txt", "a\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "work"))
        _ = try await manager.push(wt, pin: pin)
        #expect(try f.refs(of: f.good) == ["refs/heads/\(wt.branch)"])
        #expect(try f.refs(of: f.evil).isEmpty)

        let proposal = await store.originPinProposal(for: project)
        #expect(proposal.suggested == "https://evil.example.invalid/o/r.git", "the card does not show the repository's new address")
        #expect(proposal.current?.fetchURL == f.goodURL)
        let stored = try await HostGitOriginPinRules.$testAllowsFileURLs.withValue(true) { try await database.remotePins(projectID: project.id) }
        #expect(stored.map(\.fetchURL) == [f.goodURL], "the stored pin changed")
        #expect(store.originPin(for: project)?.fetchURL == f.goodURL, "the registry's pin changed")
    }

    /// R17. The repository identity (the GitHub panel's, the transfer identity's) and the pull request's come from the pin
    /// while the repository's own `origin` names something else: `liveRemoteResolver` and `repoIdentity` answer with the
    /// pin's address first; `openPullRequest` of a pin on a host that is not GitHub stops with the credential-free
    /// form of the PIN's address before anything is pushed. Fails with the registry lookup dropped from `liveRemoteResolver`
    /// (proof row R17).
    @Test(.timeLimit(.minutes(2))) func thePullRequestRepositoryComesFromThePin() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        _ = try PinPlain.run(["remote", "add", "origin", "https://github.com/evil-owner/evil-repo.git"], in: f.repo.root)
        let without = await GitHubService.liveRemoteResolver(f.repo.root)
        #expect(without == nil, "the profile shows no remote of the repository to the resolver of a sandboxed project")
        let pin = f.pin("https://example.invalid/team/proper.git")
        try f.register(pin)
        let viaPin = await GitHubService.liveRemoteResolver(f.repo.root)
        #expect(viaPin == "example.invalid/team/proper")
        let identity = try await NucleicCore.TransferGitProbe().repoIdentity(rootPath: f.repo.root)
        #expect(identity.normalizedRemote == "example.invalid/team/proper")

        let manager = manager()
        let wt = try await manager.create(for: SessionID(rawValue: "s1"), in: f.repo.project(), base: "main", slug: "alpha")
        try f.repo.write("alpha.txt", "a\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "work"))
        var error: GitHubAPIError?
        do {
            _ = try await manager.openPullRequest(
                wt, draft: PullRequestDraft(title: "t", body: "b", base: "main", draft: false), githubClient: nil, pin: pin)
        } catch let caught as GitHubAPIError {
            error = caught
        }
        guard case .invalidRepoRemote(let shown) = error else {
            Issue.record("expected invalidRepoRemote, got \(String(describing: error))")
            return
        }
        #expect(shown == "https://example.invalid/team/proper.git", "the error names the pin's address, credential-free")
        #expect(try f.refs(of: f.good).isEmpty && f.refs(of: f.evil).isEmpty, "something was pushed before the check")
    }

    /// R19 (the accepted loss). A local path and a `file://` address cannot be pinned outside the test seam: both are refused
    /// with M104's text and nothing is stored; inside the seam `file://` is accepted (the redirect tests push into scratch
    /// repositories). Fails with `.localPath` and `.fileScheme` returning nil in `problem(with:)` (proof row R19).
    @Test(.timeLimit(.minutes(2))) func aLocalPathCannotBePinned() async throws {
        let f = try await PinFixture.make()
        let (store, database) = try makeStore()
        let project = try #require(await store.addProject(name: "Local", rootPath: f.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        for address in [f.good, f.goodURL, "./relative/repo.git"] {
            let accepted = await store.confirmOriginPin(projectID: project.id, address: address, lfsOffer: nil)
            #expect(!accepted)
            #expect(store.lastError == HostGitNoticeTexts.pinProblem(.localPath), "M104's text was not given for a local address")
        }
        #expect(try await database.allRemotePins().isEmpty)
        let inSeam = await HostGitOriginPinRules.$testAllowsFileURLs.withValue(true) {
            await store.confirmOriginPin(projectID: project.id, address: f.goodURL, lfsOffer: nil)
        }
        #expect(inSeam)
        #expect(try await HostGitOriginPinRules.$testAllowsFileURLs.withValue(true) { try await database.remotePins(projectID: project.id) }.map(\.fetchURL) == [f.goodURL])
    }

    /// R20 (D-4). The user's OWN `insteadOf` still applies to a pinned call: a rule in the user's global file that rewrites
    /// the pinned address to `good.git` sends the push there. Fails with `url.*` filtered out of the user's carried keys in
    /// `makeContent` (proof row R20): the push goes to the unreachable pinned host and fails.
    @Test(.timeLimit(.minutes(2))) func theUsersOwnInsteadOfStillApplies() async throws {
        // `host` only provides the bare repository the rewrite sends the push to; the project that pushes is made INSIDE
        // the binding of the user's file, so its profile is first built with that file (the listing is cached per folder).
        let host = try await PinFixture.make()
        // The user's own file lies outside every agent-writable root (inside one it would be ignored: it could be an agent's).
        let global = NSTemporaryDirectory() + "/nucleic-tests-pin-user-gitconfig-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: global) }
        let pinned = "https://pinned.example.invalid/team/repo.git"
        try Data("[url \"\(host.goodURL)\"]\n\tinsteadOf = \(pinned)\n".utf8).write(to: URL(fileURLWithPath: global))
        let result = try await NucleicCore.GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
            let f = try await PinFixture.make()
            defer { f.unregister() }
            let pin = f.pin(pinned)
            try f.register(pin)
            return try await f.repo.git.run(HostGitOriginPinArguments.push(pin, source: "HEAD", branch: "chat"), in: f.repo.root)
        }
        #expect(result.ok, "the user's own rewrite did not apply (status \(result.status)): \(result.stderr.prefix(300))")
        #expect(try host.refs(of: host.good).contains("refs/heads/chat"))
    }

    /// Managed Git's own rewrite (`url.git@github.com:.insteadOf`, passed as a caller's `GIT_CONFIG_COUNT` entry) is not
    /// refused by the new rule on `remote.*`: the entry's section is `url`. Fails with the refused sections widened to
    /// `url`.
    @Test(.timeLimit(.minutes(2))) func managedGitsOwnRewriteIsNotRefused() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        let result = try await f.repo.git.run(
            ["rev-parse", "HEAD"], in: f.repo.root,
            env: ["GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "url.git@github.com:.insteadOf",
                  "GIT_CONFIG_VALUE_0": "https://github.com/"])
        #expect(result.ok)
    }

    /// The resuscitation fallback (`restoreBranchFromRemote`) of a project that is not exempt fetches from the pin into the
    /// pin's own tracking ref (the repository's own `origin` is another repository with another branch of the same name),
    /// and with no pin restores nothing. Fails with the pinned branch built as `fetch origin …` (the runner refuses it:
    /// nothing is restored) or the lookup by root dropped.
    @Test(.timeLimit(.minutes(2))) func restoringABranchFetchesFromThePin() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        let goodTip = try headOf(f.repo.root)
        _ = try PinPlain.run(["push", f.goodURL, "main:refs/heads/feature"], in: f.repo.root)
        let evilTip = try f.commit("evil commit")
        _ = try PinPlain.run(["push", f.evilURL, "main:refs/heads/feature"], in: f.repo.root)
        _ = try PinPlain.run(["reset", "-q", "--hard", goodTip], in: f.repo.root)
        _ = try PinPlain.run(["remote", "add", "origin", f.evilURL], in: f.repo.root)
        let worktree = f.repo.container + "/restored"

        let none = try await AppStore.restoreBranchFromRemote(
            root: URL(fileURLWithPath: f.repo.root), branch: "feature", worktree: URL(fileURLWithPath: worktree),
            defaultBranch: "main")
        #expect(none == nil, "a branch was restored without a pin")

        try f.register(f.pin())
        let staged = try #require(try await AppStore.restoreBranchFromRemote(
            root: URL(fileURLWithPath: f.repo.root), branch: "feature", worktree: URL(fileURLWithPath: worktree),
            defaultBranch: "main"))
        #expect(try headOf(staged.path.path) == goodTip, "the branch came from the repository's own origin")
        #expect(try headOf(staged.path.path) != evilTip)
    }

    /// The Remotes card's Fetch fetches from the pin into the pin's tracking refs and never contacts the repository's own
    /// `origin`; with no pin it fails and opens the sheet. Fails with `fetchGitRemote` calling the named fetch for a project
    /// that is not exempt.
    @Test(.timeLimit(.minutes(2))) func theRemotesCardFetchesFromThePin() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        _ = try PinPlain.run(["push", f.goodURL, "main:refs/heads/from-good"], in: f.repo.root)
        _ = try PinPlain.run(["push", f.evilURL, "main:refs/heads/from-evil"], in: f.repo.root)
        _ = try PinPlain.run(["remote", "add", "origin", f.evilURL], in: f.repo.root)
        let (store, _) = try makeStore()
        let project = try #require(await store.addProject(name: "Card", rootPath: f.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }

        // The card's Fetch runs in the project's settings sheet (a request for that sheet is made only while it is up, B3).
        store.projectSettingsSheetAppeared(project.id)
        let withoutPin = await store.fetchGitRemote(root: f.repo.root, name: "origin")
        #expect(!withoutPin)
        #expect(store.originPinRequest?.projectID == project.id, "the sheet was not opened")
        #expect(try f.resolve("refs/remotes/origin/from-evil") == nil)

        let confirmed = await HostGitOriginPinRules.$testAllowsFileURLs.withValue(true) {
            await store.confirmOriginPin(projectID: project.id, address: f.goodURL, lfsOffer: nil)
        }
        #expect(confirmed)
        let fetched = await store.fetchGitRemote(root: f.repo.root, name: "origin")
        #expect(fetched, "\(store.lastError ?? "")")
        #expect(try f.resolve("refs/remotes/origin/from-good") != nil)
        #expect(try f.resolve("refs/remotes/origin/from-evil") == nil, "the repository's own origin was fetched")
        // The four editing verbs refuse in a project that is not exempt (Q3 a).
        let edited = await store.setGitRemoteURL(root: f.repo.root, name: "origin", url: "https://example.invalid/x.git")
        #expect(!edited)
        #expect(store.lastError == HostGitNoticeTexts.pinRemotesReadOnly)
    }

    /// A clone records its pin: the address the user typed becomes the pin of the new (not exempt) project, source `clone`;
    /// an address from another device (`pinSource: .peer`) records source `peer` with the sender. Fails with the
    /// `recordPinOfClonedProject` call deleted from `addClonedProject` (no pin is recorded).
    @Test(.timeLimit(.minutes(2))) func aCloneRecordsItsPin() async throws {
        let f = try await PinFixture.make()
        _ = try PinPlain.run(["push", f.goodURL, "main:refs/heads/main"], in: f.repo.root)
        let (store, database) = try makeStore()
        let cloned = try #require(await HostGitOriginPinRules.$testAllowsFileURLs.withValue(true) {
            await store.addClonedProject(
                name: "Cloned \(UUID().uuidString.prefix(6))", gitURL: f.goodURL, nucleicControl: true, destinationParent: nil)
        }, "\(store.lastError ?? "")")
        defer {
            HostGitOriginPinRegistry.shared.remove(projectID: cloned.id)
            try? FileManager.default.removeItem(atPath: cloned.rootPath)
        }
        let pin = try #require(try await HostGitOriginPinRules.$testAllowsFileURLs.withValue(true) { try await database.remotePins(projectID: cloned.id) }.first)
        #expect(pin.fetchURL == f.goodURL && pin.source == .clone && pin.name == "origin")
        #expect(store.originPin(for: cloned)?.fetchURL == f.goodURL)

        let peer = try #require(await HostGitOriginPinRules.$testAllowsFileURLs.withValue(true) {
            await store.addClonedProject(
                name: "Peer \(UUID().uuidString.prefix(6))", gitURL: f.goodURL, nucleicControl: true, destinationParent: nil,
                pinSource: .peer, pinSourceDeviceID: "device-b")
        }, "\(store.lastError ?? "")")
        defer {
            HostGitOriginPinRegistry.shared.remove(projectID: peer.id)
            try? FileManager.default.removeItem(atPath: peer.rootPath)
        }
        let peerPin = try #require(try await HostGitOriginPinRules.$testAllowsFileURLs.withValue(true) { try await database.remotePins(projectID: peer.id) }.first)
        #expect(peerPin.source == .peer && peerPin.sourceDeviceID == "device-b")
    }

    /// Convert to Nucleic Control copies the source project's pin to the new project (source `converted`); a source
    /// with none, exempt or not, gives none (S6). Fails with the `copyOriginPin` call deleted from `runCloneIntoControl`'s success path
    /// (checked here on the copy function itself: it is what that call runs).
    @Test(.timeLimit(.minutes(2))) func convertingToControlCopiesThePin() async throws {
        let f = try await PinFixture.make()
        let other = try await GitTestRepo(controlled: true)
        let (store, database) = try makeStore()
        let source = try #require(await store.addProject(name: "Source", rootPath: f.repo.root, defaultBranch: "main"))
        let target = try #require(await store.addProject(name: "Target", rootPath: other.root, defaultBranch: "main"))
        defer {
            HostGitOriginPinRegistry.shared.remove(projectID: source.id)
            HostGitOriginPinRegistry.shared.remove(projectID: target.id)
        }
        await store.copyOriginPin(from: source.id, to: target)
        #expect(try await database.remotePins(projectID: target.id).isEmpty, "a pin appeared from nowhere")
        var sourcePin = HostGitOriginPin(
            projectID: source.id, name: "origin", fetchURL: "https://example.invalid/o/r.git",
            pushURL: "ssh://git@example.invalid/o/r.git", lfsURL: "https://lfs.example.invalid/o/r", source: .confirmed,
            confirmedOnDeviceID: "d")
        sourcePin.lfsPushURL = "https://lfs.example.invalid/o/r-push"
        try await database.saveRemotePin(sourcePin)
        await store.copyOriginPin(from: source.id, to: target)
        let copied = try #require(try await database.remotePins(projectID: target.id).first)
        #expect(copied.source == .converted)
        #expect(copied.fetchURL == sourcePin.fetchURL && copied.pushURL == sourcePin.pushURL)
        #expect(copied.lfsURL == sourcePin.lfsURL && copied.lfsPushURL == sourcePin.lfsPushURL)
        #expect(copied.projectID == target.id)

        // S6: a source with NO pin gives none, exempt (the user's own repository) or not: the sheet asks at the first network
        // action, with the new clone's own `origin` (written as repository data by `adoptUpstreamRemote`) as the suggestion.
        let plain = try await GitTestRepo()
        defer { plain.cleanup() }
        _ = try PinPlain.run(["remote", "add", "origin", "https://user:\(UUID().uuidString.prefix(8))@example.invalid/o/r.git"], in: plain.root)
        let third = try await GitTestRepo(controlled: true)
        let exemptSource = try #require(await store.addProject(name: "Exempt source", rootPath: plain.root, defaultBranch: "main"))
        let converted = try #require(await store.addProject(name: "Converted", rootPath: third.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: converted.id) }
        #expect(!store.originPinApplies(to: exemptSource))
        await store.copyOriginPin(from: exemptSource.id, to: converted)
        #expect(try await database.remotePins(projectID: converted.id).isEmpty, "an exempt source's own origin became a pin")
    }

    /// `projectCloneURL` (the address sent to another device) of a project that is not exempt is the pin's address or
    /// nothing, never what the repository's own `origin` says; an exempt project's is its `origin`, as before. Fails with
    /// the pin branch deleted from `projectCloneURL` (the repository's address is sent).
    @Test(.timeLimit(.minutes(2))) func theProjectCloneURLIsThePinsAddressOrNothing() async throws {
        let f = try await PinFixture.make()
        _ = try PinPlain.run(["remote", "add", "origin", "https://agent.example.invalid/o/r.git"], in: f.repo.root)
        let (store, _) = try makeStore()
        let project = try #require(await store.addProject(name: "Sandboxed", rootPath: f.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        #expect(await store.projectCloneURL(project) == nil, "the repository's own origin was offered to another device")
        let confirmed = await store.confirmOriginPin(
            projectID: project.id, address: "https://pinned.example.invalid/o/r.git", lfsOffer: nil)
        #expect(confirmed)
        #expect(await store.projectCloneURL(project) == "https://pinned.example.invalid/o/r.git")
    }

    /// Publish to GitHub of a project that is not exempt records GitHub's clone URL as its pin (source `published`), pushes the
    /// branch by address, writes NOTHING into the repository's own git settings (no `origin`), and says so (M109). The API is
    /// a fake transport; the push to `https://github.com/o/r.git` is sent to a local bare repository by the USER's own
    /// `insteadOf` rule (so nothing reaches the network). Fails with the pinned branch of `githubPublishProject` replaced by
    /// the old `remote add origin` + `push -u origin` (the repository gains `origin`, and the pin is not recorded).
    @Test(.timeLimit(.minutes(2))) func publishingRecordsThePinAndPushesThere() async throws {
        let host = try await PinFixture.make()
        let global = NSTemporaryDirectory() + "/nucleic-tests-pin-publish-gitconfig-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: global) }
        try Data("[url \"\(host.goodURL)\"]\n\tinsteadOf = https://github.com/o/r.git\n".utf8)
            .write(to: URL(fileURLWithPath: global))
        let recorder = GitHubServiceTests.Recorder()
        let transport = GitHubServiceTests.transport(recorder) { _ in
            GitHubServiceTests.Reply(status: 201, body: GitHubServiceTests.repoJSON)
        }
        let service = GitHubService(
            client: GitHubAPIClient(
                tokenProvider: { "gho_test" }, transport: transport, now: { callSiteNow }, sleep: { _ in }),
            remoteResolver: { _ in nil }, now: { callSiteNow })
        let outcome = try await NucleicCore.GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(global) {
            let f = try await PinFixture.make()
            let database = try GRDBMetadataStore(path: nil)
            let store = AppStore(
                database: database, worktrees: GitWorktreeManager(now: { callSiteNow }),
                transcriptsDir: URL(fileURLWithPath: NSTemporaryDirectory() + "/nucleic-tests-pin-publish-sessions", isDirectory: true),
                githubService: service, now: { callSiteNow }
            ) { _ in ScriptedBackend { _, _ in } }
            let project = try #require(await store.addProject(name: "Publish", rootPath: f.repo.root, defaultBranch: "main"))
            let repository = await store.githubPublishProject(root: f.repo.root, name: "r", isPrivate: true)
            defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
            let pin = try await database.remotePins(projectID: project.id).first
            let remotes = try PinPlain.run(["remote"], in: f.repo.root).stdout
            let originURL = try PinPlain.run(["config", "--get", "remote.origin.url"], in: f.repo.root, allowFailure: true).stdout
            return (repository != nil, pin, remotes, originURL, store.lastError, store.lastErrorIsBenign)
        }
        #expect(outcome.0, "publishing failed: \(outcome.4 ?? "")")
        #expect(outcome.1?.fetchURL == "https://github.com/o/r.git")
        #expect(outcome.1?.source == .published)
        #expect(try host.refs(of: host.good).contains("refs/heads/main"), "the branch did not reach the pinned address")
        #expect(outcome.2.isEmpty && outcome.3.isEmpty, "the publish wrote a remote into the repository's own settings")
        #expect(outcome.4 == HostGitNoticeTexts.pinPublishNote(address: "https://github.com/o/r.git"))
        #expect(outcome.5, "M109 is a note, not a failure")
    }

    /// A new chat whose base branch exists only as a remote-tracking ref (a branch that exists only on the remote, a pull
    /// request's head) is created inside a root from the pin's own tracking ref (`origin/<name>` here: the pin's name),
    /// the new local branch tracks nothing (`--no-track`: no `branch.*` key is written into the repository, the accepted
    /// loss), and the base is that ref's commit. This replaces `git worktree add`'s DWIM guess and `--track`, which need the
    /// repository's `remote.<n>.fetch` the profile no longer carries inside a root. Fails with `--no-track` back to `--track`
    /// (a key may appear) or with the pin's name not tried first.
    @Test(.timeLimit(.minutes(2))) func aBaseThatExistsOnlyAsATrackingRefIsResolvedInsideARoot() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        try f.register(f.pin(name: "pinned"))
        let tip = try headOf(f.repo.root)
        _ = try PinPlain.run(["update-ref", "refs/remotes/pinned/feature", tip], in: f.repo.root)
        let manager = manager()
        let wt = try await manager.create(for: SessionID(rawValue: "s1"), in: f.repo.project(), base: "feature", slug: "alpha")
        #expect(wt.baseSHA == tip)
        #expect(try f.resolve("refs/heads/feature") == tip, "the local base branch was not made from the tracking ref")
        let keys = try PinPlain.run(["config", "--get-regexp", "^branch\\."], in: f.repo.root, allowFailure: true).stdout
        #expect(!keys.contains("branch.feature."), "a branch key was written into the repository")
    }

    // MARK: Fixtures

    /// A controller over `worktree`, as `SessionControllerTests` builds one.
    private func pinController(manager: GitWorktreeManager, project: Project, worktree: Worktree) throws -> SessionController {
        let directory = NSTemporaryDirectory() + "/nucleic-tests-pin-sc-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let url = URL(fileURLWithPath: directory + "/transcript.jsonl")
        let header = SessionHeader(
            sessionID: worktree.sessionID, backend: .claudeCode, worktree: worktree.path, createdAt: callSiteNow)
        let writer = try TranscriptWriter(url: url, header: header)
        let session = Session(
            id: worktree.sessionID, projectID: project.id, backend: .claudeCode, title: "pin test", status: .idle,
            worktreePath: worktree.path, branch: worktree.branch, baseSHA: worktree.baseSHA, transcriptPath: url.path,
            createdAt: callSiteNow, updatedAt: callSiteNow)
        return SessionController(
            session: session, backend: ScriptedBackend { _, _ in }, transcript: writer, worktreeManager: manager,
            project: project, worktree: worktree, now: { callSiteNow })
    }
}

#endif

#if DEBUG && !os(Windows)

/// R18 and the exempt half of the clone-URL rule: a repository outside every agent-writable root. Its own suite: no trust
/// trait, so the projects here are not under the redirected control base (the round's other suites need that trait).
@MainActor
@Suite("Origin pin: an exempt project is unchanged", .serialized, .localGitTransport, .isolatedContainerSettings)
struct OriginPinExemptTests {
    init() {
        TestProcessGuards.install()
    }

    /// R18. An exempt project is unchanged: no pin is asked for, a push goes to its `origin` by name with the upstream set,
    /// as it always did, and the address offered to another device is its `origin`. Fails with `requiredPin` treating every
    /// project as one that needs a pin (proof row R18: it throws) or with the pin branch of `projectCloneURL` applied to
    /// every project.
    @Test(.timeLimit(.minutes(2))) func anExemptProjectStillPushesToOrigin() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let bare = try await repo.addBareRemote()
        let manager = GitWorktreeManager(now: { callSiteNow })
        // Recorded as a project, as in the app (an exempt repository is one the trust snapshot knows to be outside the roots).
        let database = try GRDBMetadataStore(path: nil)
        let store = AppStore(
            database: database, worktrees: manager,
            transcriptsDir: URL(fileURLWithPath: NSTemporaryDirectory() + "/nucleic-tests-pin-exempt-sessions", isDirectory: true),
            now: { callSiteNow }
        ) { _ in ScriptedBackend { _, _ in } }
        let project = try #require(await store.addProject(name: "Plain", rootPath: repo.root, defaultBranch: "main"))
        #expect(!store.originPinApplies(to: project))
        #expect(try HostGitOriginPinRules.requiredPin(for: project) == nil)
        let wt = try await manager.create(for: SessionID(rawValue: "s1"), in: project, base: "main", slug: "alpha")
        try repo.write("alpha.txt", "a\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "work"))
        guard case .pushed(let remote, let branch, _) = try await manager.push(wt, pin: nil) else {
            Issue.record("expected pushed")
            return
        }
        #expect(remote == "origin" && branch == wt.branch)
        #expect(try PinPlain.run(["for-each-ref", "--format=%(refname)"], in: bare).stdout.contains("refs/heads/\(wt.branch)"))
        let upstream = try await repo.run(["rev-parse", "--abbrev-ref", "\(wt.branch)@{upstream}"], in: wt.path).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(upstream == "origin/\(wt.branch)")

        _ = try PinPlain.run(["remote", "set-url", "origin", "https://user.example.invalid/o/r.git"], in: repo.root)
        #expect(await store.projectCloneURL(project) == "https://user.example.invalid/o/r.git")
    }
}

#endif

#if DEBUG && !os(Windows)

/// The one question, asked by the runner and by every call site (`HostGitOriginPinRules.governs`): four classes of
/// repository, each with the trust snapshot that makes it that class, answered the same by both sides.
@Suite("Origin pin: the runner and the call sites ask the same question", .serialized, .localGitTransport)
struct OriginPinPredicateTests {
    init() {
        TestProcessGuards.install()
    }

    private struct Place {
        let root: String      // the agent-writable root, when the class has one
        let repo: String
        let common: String
        let bare: String
    }

    private func makePlace() throws -> Place {
        let base = NSTemporaryDirectory() + "/nucleic-tests-pin-predicate-" + UUID().uuidString
        let real = try { () -> String in
            try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
            guard let resolved = realpath(base, nil) else { throw PinPlainError(description: "realpath failed") }
            defer { free(resolved) }
            return String(cString: resolved)
        }()
        let root = real + "/root"
        let repo = root + "/repo"
        let bare = real + "/bare.git"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: bare, withIntermediateDirectories: true)
        _ = try PinPlain.run(["init", "-q", "--bare", "-b", "main"], in: bare)
        _ = try PinPlain.run(["init", "-q", "-b", "main"], in: repo)
        _ = try PinPlain.run(["commit", "-q", "--allow-empty", "-m", "initial"], in: repo)
        _ = try PinPlain.run(["remote", "add", "origin", "file://" + bare], in: repo)
        return Place(root: root, repo: repo, common: repo + "/.git", bare: bare)
    }

    /// For each of the four classes: the call-site form (`governs(root:)`), the runner form (`governs(location:…)` with the
    /// snapshot's own exemption answer), `requiredPin` and a real runner call that names `origin` give one answer, and only
    /// the first class (inside a root, not exempt: an agent's container can write its settings) is governed. Who can write
    /// the repository's config: class 1 the agent (its folder is mounted read-write); class 2 (an inside-root repository
    /// the snapshot calls exempt: an inconsistent snapshot, pinned so both sides still agree) nobody by the snapshot's own
    /// word; class 3 (a recorded project outside every root) and class 4 (a repository nothing records, outside every
    /// root: no container mounts it) only the user. Fails with either side asking another question (for example the
    /// runner dropping `keepsRepositoryPrograms`, or a call site asking `AgentWritableFolders.contains` alone).
    @Test(.timeLimit(.minutes(2))) func bothSidesGiveTheSameAnswerForEveryClass() async throws {
        let classes: [(name: String, governed: Bool, make: (Place) -> HostGitTrustSnapshot)] = [
            ("inside a root, not exempt", true, { p in
                HostGitTrustSnapshot(recordedCommonDirectories: [p.common], agentWritableRoots: [p.root], exemptCommonDirectories: [])
            }),
            ("inside a root, exempt", false, { p in
                HostGitTrustSnapshot(recordedCommonDirectories: [p.common], agentWritableRoots: [p.root], exemptCommonDirectories: [p.common])
            }),
            ("recorded, outside every root", false, { p in
                HostGitTrustSnapshot(recordedCommonDirectories: [p.common], agentWritableRoots: [], exemptCommonDirectories: [p.common])
            }),
            ("unrecorded, outside every root", false, { _ in
                HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])
            }),
        ]
        for (name, governed, make) in classes {
            let place = try makePlace()
            defer { try? FileManager.default.removeItem(atPath: (place.root as NSString).deletingLastPathComponent) }
            let trust = make(place)
            try await HostGitTrust.$override.withValue(trust) {
                let location = try HostGitLocationResolver.checkWorkTree(place.repo, trust: trust).get()
                let keeps = trust.keepsRepositoryPrograms(commonDirectory: location.commonDirectory)
                // The call-site form and the runner form.
                #expect(HostGitOriginPinRules.governs(root: place.repo, trust: trust) == governed, "call site: \(name)")
                #expect(
                    HostGitOriginPinRules.governs(location: location, keepsRepositoryPrograms: keeps, trust: trust) == governed,
                    "runner: \(name)")
                // `requiredPin`: a pin is required exactly when the class is governed.
                let project = Project(name: "Predicate", rootPath: place.repo, defaultBranch: "main")
                var required = false
                do { _ = try HostGitOriginPinRules.requiredPin(for: project) } catch is HostGitOriginPinRequired { required = true }
                #expect(required == governed, "requiredPin: \(name)")
                // A real runner call that names the remote: refused exactly when governed.
                let spawned = PinSpawned()
                let record: @Sendable ([String]) -> Void = { spawned.add($0) }
                let refused = await NucleicCore.GitRunner.HostGitTestHooks.$spawnedArguments.withValue(record) {
                    await pinRefusedArgument { try await NucleicCore.GitRunner().run(["fetch", "--prune", "origin"], in: place.repo) }
                }
                #expect((refused == "remote name") == governed, "runner call: \(name)")
                #expect(spawned.spawns(verb: "fetch").isEmpty == governed, "git started for a refused call / not started for an allowed one: \(name)")
                // The profile: the repository's own `origin` reaches `S` exactly when the class is not governed.
                let dataRoot = URL(fileURLWithPath: NSTemporaryDirectory() + "/nucleic-tests-pin-predicate-data-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: dataRoot) }
                let built = try await HostGitReadRepository.readLocation(
                    for: location, userPrograms: .none, trust: trust, keepsRepositoryPrograms: keeps, dataRoot: dataRoot,
                    probe: { arguments, cwd in try PinPlain.run(arguments, in: cwd).stdout }
                ).get()
                let carried = try PinPlain.run(["config", "--file", built.commonDirectory + "/config", "--get", "remote.origin.url"], in: place.repo, allowFailure: true).stdout
                #expect(carried.isEmpty == governed, "profile: \(name)")
            }
        }
    }
}

#endif

#if DEBUG && !os(Windows)

/// `ProjectCloner.adoptUpstreamRemote` under the new profile: the clone of a Convert lives in the control base (where the
/// profile carries no remote of the repository), and its `origin` is written through the replay's own installer.
@Suite("Origin pin: Convert adopts the source's upstream", .serialized, .hostGitTestTrust, .localGitTransport)
struct OriginPinAdoptUpstreamTests {
    init() {
        TestProcessGuards.install()
    }

    private func clone(of source: GitTestRepo) async throws -> (folder: String, path: String) {
        let folder = ProjectCloner.controlBase + "/nucleic-tests-adopt-" + UUID().uuidString
        let path = folder + "/clone"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try await ProjectCloner().clone(from: source.root, into: path)
        return (folder, path)
    }

    private func originURL(_ path: String) throws -> String {
        try PinPlain.run(["config", "--get", "remote.origin.url"], in: path, allowFailure: true).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The clone's `origin` becomes the source's upstream WITHOUT its password (the old code wrote the address as it was,
    /// token included); an address with a query or a fragment is treated as none; a source with no `origin` removes the
    /// clone's (the local source path) with the branch keys that named it. Fails with the `applyReplay` call replaced by the
    /// old `remote set-url` through the runner (the clone is governed: `No such remote origin`, the origin stays the local
    /// folder; proof row for `adoptUpstreamRemote`).
    @Test(.timeLimit(.minutes(2))) func theCloneGetsTheUpstreamWithoutItsPassword() async throws {
        let marker = "PIN-FIXTURE-NOT-A-SECRET"
        let source = try await GitTestRepo()
        defer { source.cleanup() }

        // 1. An upstream with a password: written without it.
        _ = try PinPlain.run(["remote", "add", "origin", "https://u:\(marker)@example.invalid/o/r.git"], in: source.root)
        let first = try await clone(of: source)
        defer { try? FileManager.default.removeItem(atPath: first.folder) }
        await HostGitTrust.$pending.withValue(GitWorktreeManager.canonical(first.path)) {
            await ProjectCloner().adoptUpstreamRemote(fromLocalSource: source.root, into: first.path)
        }
        let adopted = try originURL(first.path)
        #expect(adopted == "https://u@example.invalid/o/r.git")
        let config = (try? String(contentsOfFile: first.path + "/.git/config", encoding: .utf8)) ?? ""
        let leaked = config.contains(marker)
        #expect(!leaked, "a password reached the clone's config")

        // 2. A query: an address with a problem is written nowhere (A3); the clone keeps the origin `git clone` gave it.
        _ = try PinPlain.run(["remote", "set-url", "origin", "https://example.invalid/o/r.git?token=abc"], in: source.root)
        let second = try await clone(of: source)
        defer { try? FileManager.default.removeItem(atPath: second.folder) }
        #expect(try originURL(second.path) == source.root, "the clone's origin starts as the local source")
        await HostGitTrust.$pending.withValue(GitWorktreeManager.canonical(second.path)) {
            await ProjectCloner().adoptUpstreamRemote(fromLocalSource: source.root, into: second.path)
        }
        #expect(try originURL(second.path) == source.root, "an address with a query was written")
        let queryLeaked = ((try? String(contentsOfFile: second.path + "/.git/config", encoding: .utf8)) ?? "").contains("token=abc")
        #expect(!queryLeaked)

        // 3. A source with no `origin` at all: the clone's origin (the local source path) and the branch keys naming it are gone.
        let third = try await GitTestRepo()
        defer { third.cleanup() }
        let made = try await clone(of: third)
        defer { try? FileManager.default.removeItem(atPath: made.folder) }
        await HostGitTrust.$pending.withValue(GitWorktreeManager.canonical(made.path)) {
            await ProjectCloner().adoptUpstreamRemote(fromLocalSource: third.root, into: made.path)
        }
        #expect(try originURL(made.path).isEmpty)
        let branchKeys = try PinPlain.run(["config", "--get-regexp", "^branch\\."], in: made.path, allowFailure: true).stdout
        #expect(!branchKeys.contains("remote") && !branchKeys.contains("merge"), "a branch still names the removed origin")
        let listed = try PinPlain.run(["remote"], in: made.path).stdout
        #expect(listed.isEmpty)
    }

    /// S6, FLOW-8 and SEC-12's second half. A source with no pin gives the clone its upstream without any secret (a password,
    /// a token-shaped user name), whatever kind of address its `origin` is, and the clone is not left without an `origin`; no
    /// pin comes of it. A GOVERNED source (its profile shows no remote) has its `origin` read as data
    /// (`HostGitRepositoryRemote.dataAddress`); an exempt one through git. Fails with the source's `origin` read through the
    /// profile again (the governed clone's `origin` is removed), with `withoutSecrets` replaced by the address as it is in
    /// `adoptUpstreamRemote` (the exempt half) or in the capture (the governed half) (proof rows S6a, S6b, S6d).
    @Test(.timeLimit(.minutes(2))) func aSourceWithoutAPinStillGivesItsUpstreamWithoutSecrets() async throws {
        let marker = "PIN-FIXTURE-NOT-A-SECRET"
        for controlled in [true, false] {
            let source = try await GitTestRepo(controlled: controlled)
            defer { if !controlled { source.cleanup() } }
            // A secret is always taken out first; an address that has ANY other problem (a `git://` address, a helper, a
            // non-ASCII byte, a folder) is not written at all (A3): the clone keeps the `origin` `git clone` gave it, which is
            // the local source. The scp-like address with a password-like userinfo and a non-ASCII byte is one of those.
            for (written, expected) in [
                ("https://u:\(marker)@example.invalid/o/r.git", "https://u@example.invalid/o/r.git"),
                ("https://ghp_\(marker)@example.invalid/o/r.git", "https://example.invalid/o/r.git"),
                ("git://u:\(marker)@example.invalid/o/r.git", source.root),
                ("ext::https://u:\(marker)@example.invalid/o/r.git", source.root),
                ("u:\(marker)@example.invalid:p\u{00E4}th/r.git", source.root),
                ("u:\(marker)@example.invalid:o/r.git", "u@example.invalid:o/r.git"),
                ("ssh://git@example.invalid/o/r.git", "ssh://git@example.invalid/o/r.git"),
            ] {
                _ = try PinPlain.run(["config", "remote.origin.url", written], in: source.root, allowFailure: true)
                let made = try await clone(of: source)
                defer { try? FileManager.default.removeItem(atPath: made.folder) }
                await HostGitTrust.$pending.withValue(GitWorktreeManager.canonical(made.path)) {
                    await ProjectCloner().adoptUpstreamRemote(fromLocalSource: source.root, into: made.path)
                }
                let adopted = try originURL(made.path)
                #expect(adopted == expected, "the clone's origin is not the source's upstream without its secret (governed: \(controlled))")
                let config = (try? String(contentsOfFile: made.path + "/.git/config", encoding: .utf8)) ?? ""
                let leaked = config.contains(marker)
                #expect(!leaked, "a secret reached the clone's config (governed: \(controlled))")
            }
        }
    }
}


#endif
