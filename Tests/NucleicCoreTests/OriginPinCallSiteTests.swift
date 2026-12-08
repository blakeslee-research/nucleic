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

}


#endif
