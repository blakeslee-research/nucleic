import Foundation
import Testing

@testable import NucleicCore

@Suite("Inactive worktree artifact sweeper")
struct InactiveWorktreeArtifactSweeperTests {
    @Test func protectsInFlightTurnThenCleansWhenItBecomesInactive() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        try repo.write(".gitignore", ".build/\n.env\n")
        try await repo.run(["add", ".gitignore"])
        try await repo.run(["commit", "-m", "ignore build output"])

        let database = try GRDBMetadataStore(path: nil)
        let manager = GitWorktreeManager()
        let project = repo.project()
        try await database.saveProject(project)
        let id = SessionID.generate()
        let worktree = try await manager.create(
            for: id, in: project, base: "main", slug: "swept")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var session = Session(
            id: id, projectID: project.id, backend: .codex, title: "swept",
            status: .running, worktreePath: worktree.path, branch: worktree.branch,
            baseSHA: worktree.baseSHA, transcriptPath: "/tmp/swept.jsonl",
            createdAt: t0, updatedAt: t0)
        try await database.saveSession(session)
        try repo.write(".build/debug/large.o", "large", in: worktree.path)
        try repo.write(".env", "TOKEN=keep-me\n", in: worktree.path)

        let sweeper = InactiveWorktreeArtifactSweeper(
            database: database, worktrees: manager, interval: .seconds(60))
        await sweeper.sweep()
        #expect(FileManager.default.fileExists(atPath: (worktree.path as NSString)
            .appendingPathComponent(".build/debug/large.o")))

        session.status = .awaitingInput
        session.updatedAt = t0.addingTimeInterval(1)
        try await database.saveSession(session)
        await sweeper.sweep()

        #expect(!FileManager.default.fileExists(atPath: (worktree.path as NSString)
            .appendingPathComponent(".build")))
        #expect(repo.read(".env", in: worktree.path) == "TOKEN=keep-me\n")
    }

}

// MARK: - H3: chat folders whose git pointer names a missing admin folder

/// The sweeper does not run git in a chat folder whose `.git` pointer names an admin folder that is gone (the hardened
/// call refuses it as `pointer-mismatch` and raises the "Nucleic stopped running git" notice, every minute). Every
/// other shape still reaches the hardened call, notice included.
extension InactiveWorktreeArtifactSweeperTests {
    private struct OrphanLab {
        let repo: GitTestRepo
        let database: GRDBMetadataStore
        let manager: GitWorktreeManager
        let project: Project
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        static func make() async throws -> OrphanLab {
            let repo = try await GitTestRepo()
            do {
                try repo.write(".gitignore", ".build/\n")
                try await repo.run(["add", ".gitignore"])
                try await repo.run(["commit", "-m", "ignore build output"])
                let database = try GRDBMetadataStore(path: nil)
                let project = repo.project()
                try await database.saveProject(project)
                return OrphanLab(repo: repo, database: database, manager: GitWorktreeManager(), project: project)
            } catch {
                repo.cleanup()
                throw error
            }
        }

        /// A worktree with a generated `.build/debug/large.o` in it and, when `save`, its inactive session.
        func chat(_ slug: String, save: Bool = true) async throws -> (worktree: Worktree, session: Session) {
            let id = SessionID.generate()
            let worktree = try await manager.create(for: id, in: project, base: "main", slug: slug)
            let session = Session(
                id: id, projectID: project.id, backend: .codex, title: slug,
                status: .awaitingInput, worktreePath: worktree.path, branch: worktree.branch,
                baseSHA: worktree.baseSHA, transcriptPath: "/tmp/\(slug).jsonl",
                createdAt: t0, updatedAt: t0)
            if save { try await database.saveSession(session) }
            try repo.write(".build/debug/large.o", "large", in: worktree.path)
            return (worktree, session)
        }

        func sweeper() -> InactiveWorktreeArtifactSweeper {
            InactiveWorktreeArtifactSweeper(database: database, worktrees: manager, interval: .seconds(60))
        }

        /// One sweep with host-git logging and notices captured instead of delivered.
        func sweep(_ sweeper: InactiveWorktreeArtifactSweeper, _ capture: HostGitLogCapture) async {
            await HostGitNotices.$testCapture.withValue(capture) { await sweeper.sweep() }
        }

        /// The admin folder `<repo>/.git/worktrees/<name>` the worktree's `.git` pointer names.
        func adminFolder(of worktree: Worktree) throws -> String {
            let text = try String(
                contentsOfFile: (worktree.path as NSString).appendingPathComponent(".git"), encoding: .utf8)
            return String(text.dropFirst("gitdir: ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func point(_ worktree: Worktree, at admin: String) throws {
            try "gitdir: \(admin)\n".write(
                toFile: (worktree.path as NSString).appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        }

        func artifactExists(in worktree: Worktree) -> Bool {
            FileManager.default.fileExists(
                atPath: (worktree.path as NSString).appendingPathComponent(".build/debug/large.o"))
        }

        func save(_ session: Session, updatedAt: Date) async throws {
            var changed = session
            changed.updatedAt = updatedAt
            try await database.saveSession(changed)
        }
    }

    /// The check itself: only a regular `.git` file holding `gitdir: ` and an absolute path whose `lstat` says "no such
    /// entry" gives a target; every other shape gives nil (and so reaches the hardened call).
    @Test func onlyAMissingAbsoluteTargetOfARegularPointerIsAnOrphan() throws {
        let base = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-tests-orphan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: base) }
        let missing = base + "/gone/worktrees/x"
        let existing = base + "/there"
        try FileManager.default.createDirectory(atPath: existing, withIntermediateDirectories: true)

        func folder(_ name: String, dotGit: (String) throws -> Void) throws -> String? {
            let path = base + "/" + name
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            try dotGit(path + "/.git")
            return InactiveWorktreeArtifactSweeper.missingAdminFolder(ofWorktreeAt: path)
        }
        func file(_ content: String) -> (String) throws -> Void {
            { try Data(content.utf8).write(to: URL(fileURLWithPath: $0)) }
        }

        #expect(try folder("a-missing", dotGit: file("gitdir: \(missing)\n")) == missing)
        #expect(try folder("a-missing-crlf", dotGit: file("gitdir: \(missing)\r\n")) == missing)
        #expect(try folder("b-existing", dotGit: file("gitdir: \(existing)\n")) == nil)
        #expect(try folder("c-relative", dotGit: file("gitdir: ../gone/worktrees/x\n")) == nil)
        #expect(try folder("d-dotdot", dotGit: file("gitdir: \(base)/there/../gone\n")) == nil)
        #expect(try folder("e-no-prefix", dotGit: file("\(missing)\n")) == nil)
        #expect(try folder("f-two-spaces", dotGit: file("gitdir:  \(missing)\n")) == nil)
        #expect(try folder("g-empty", dotGit: file("")) == nil)
        #expect(try folder("h-prefix-only", dotGit: file("gitdir: \n")) == nil)
        #expect(try folder("i-nul", dotGit: { try Data("gitdir: \(missing)\u{0}x".utf8).write(to: URL(fileURLWithPath: $0)) }) == nil)
        #expect(try folder("j-not-utf8", dotGit: {
            try (Data("gitdir: ".utf8) + Data([0x2F, 0xFF, 0xFE])).write(to: URL(fileURLWithPath: $0))
        }) == nil)
        #expect(try folder("k-oversized", dotGit: file("gitdir: \(missing)/" + String(repeating: "a", count: 5000))) == nil)
        #expect(try folder("l-directory", dotGit: {
            try FileManager.default.createDirectory(atPath: $0, withIntermediateDirectories: true)
        }) == nil)
        #expect(try folder("m-link", dotGit: {
            try FileManager.default.createSymbolicLink(atPath: $0, withDestinationPath: base + "/a-missing/.git")
        }) == nil)
        #expect(try folder("n-none", dotGit: { _ in }) == nil)
        #expect(InactiveWorktreeArtifactSweeper.missingAdminFolder(ofWorktreeAt: base + "/no-such-folder") == nil)

        // L1: the `.`/`..` check works on BYTES. A `/` followed by a combining mark is one Swift `Character`, but for
        // the kernel and the resolver it is a separator, so the `..` before it is a real `..`: not skipped.
        #expect(try folder("o-dotdot-combining", dotGit: file("gitdir: \(base)/gone/../\u{301}n\n")) == nil)
        #expect(try folder("o-dot-combining", dotGit: file("gitdir: \(base)/gone/./\u{301}n\n")) == nil)
        #expect(try folder("o-trailing-dotdot", dotGit: file("gitdir: \(base)/gone/..\n")) == nil)
        // A combining mark that does not follow a `/` is part of a name: a plain missing folder.
        let accented = base + "/gone/e\u{301}"
        #expect(try folder("o-accent", dotGit: file("gitdir: \(accented)\n")) == accented)

        // T1: an `lstat` that fails with something other than ENOENT (ENOTDIR: a regular file in the path) is not
        // "absent": the folder reaches the hardened call. (The resolver calls ENOTDIR missing; this is stricter, only
        // noisier.)
        try Data("plain file".utf8).write(to: URL(fileURLWithPath: base + "/afile"))
        #expect(try folder("p-enotdir", dotGit: file("gitdir: \(base)/afile/worktrees/x\n")) == nil)
        #expect(InactiveWorktreeArtifactSweeper.isAbsent(base + "/afile/worktrees/x") == false)
        #expect(InactiveWorktreeArtifactSweeper.isAbsent(base + "/gone/worktrees/x"))
    }
}

// MARK: - H3 hot fix: no sweep before the app has published its project list

/// At launch the sweeper's first pass ran before `loadProjects()` published the project list to the host-git trust
/// (`HostGitTrust.isPublished`). In that state a healthy chat folder inside the Control folder is refused by the hardened
/// `git clean` as `pointer-mismatch` (its repository is "not recorded"), with the "Nucleic stopped running git" banner.
/// The sweep now waits: no session is visited, no git runs, no watermark or skip record is made, and one log line says so.
///
/// How the state is made real: the repository is a `GitTestRepo(controlled: true)`, so it lies under the (redirected)
/// control base, which is an agent-writable root in every snapshot, and no snapshot records it: no override, no test
/// prefixes in the scope of the sweeps (the `.hostGitTestTrust` trait is not on this suite; only the setup binds the
/// prefix), and no owner of this test published it before the sweep. What a test
/// cannot control is the process-wide list of live owners (parallel tests hold AppStores), so the start-up state is
/// reached through the seam `HostGitTrust.testStartUpUnpublished`, which makes `isPublished` false and nothing else.
extension InactiveWorktreeArtifactSweeperTests {
    /// The fixtures are made under the `.hostGitTestTrust` prefix (`setUp`): the hardened `git config`, `add`, `commit` and
    /// `worktree add` of the setup refuse a folder inside a root whose repository nobody records, which is the very
    /// refusal under test. The sweeps run outside that scope (no test prefix), so the repository is unrecorded for them
    /// until `publish()` records it with a live owner, as the store's `loadProjects()` does.
    private final class StartUpLab {
        let repo: GitTestRepo
        let database: GRDBMetadataStore
        let manager = GitWorktreeManager()
        let project: Project
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        private var owner: StartUpTrustOwner?

        private init(repo: GitTestRepo, database: GRDBMetadataStore, project: Project) {
            self.repo = repo
            self.database = database
            self.project = project
        }

        static func setUp<T>(_ body: () async throws -> T) async rethrows -> T {
            try await HostGitTrust.$testTrustedPrefixes.withValue([TestProcessGuards.trustedControlPrefix]) {
                try await body()
            }
        }

        static func make() async throws -> StartUpLab {
            try await setUp {
                let repo = try await GitTestRepo(controlled: true)
                do {
                    try repo.write(".gitignore", ".build/\n")
                    try await repo.run(["add", ".gitignore"])
                    try await repo.run(["commit", "-m", "ignore build output"])
                    let database = try GRDBMetadataStore(path: nil)
                    let project = repo.project()
                    try await database.saveProject(project)
                    return StartUpLab(repo: repo, database: database, project: project)
                } catch {
                    repo.cleanup()
                    throw error
                }
            }
        }

        /// Records the project in the trust with a live owner (the lab's), outside any test prefix.
        func publish() {
            let fresh = StartUpTrustOwner()
            HostGitTrust.merge(projects: [project], by: fresh)
            owner = fresh
        }

        /// A healthy chat folder with a generated `.build/debug/large.o` in it and its inactive session.
        func chat(_ slug: String) async throws -> Worktree {
            try await Self.setUp {
                let id = SessionID.generate()
                let worktree = try await manager.create(for: id, in: project, base: "main", slug: slug)
                try await database.saveSession(Session(
                    id: id, projectID: project.id, backend: .codex, title: slug,
                    status: .awaitingInput, worktreePath: worktree.path, branch: worktree.branch,
                    baseSHA: worktree.baseSHA, transcriptPath: "/tmp/\(slug).jsonl",
                    createdAt: t0, updatedAt: t0))
                try repo.write(".build/debug/large.o", "large", in: worktree.path)
                return worktree
            }
        }

        func sweeper() -> InactiveWorktreeArtifactSweeper {
            InactiveWorktreeArtifactSweeper(database: database, worktrees: manager, interval: .seconds(60))
        }

        func artifactExists(in worktree: Worktree) -> Bool {
            FileManager.default.fileExists(
                atPath: (worktree.path as NSString).appendingPathComponent(".build/debug/large.o"))
        }

        /// One sweep with host-git logging and notices captured instead of delivered; `startUp` binds the seam.
        func sweep(_ sweeper: InactiveWorktreeArtifactSweeper, _ capture: HostGitLogCapture, startUp: Bool) async {
            await HostGitTrust.$testStartUpUnpublished.withValue(startUp) {
                await HostGitNotices.$testCapture.withValue(capture) { await sweeper.sweep() }
            }
        }
    }

    private static func startUpRefusals(_ capture: HostGitLogCapture) -> [String] {
        capture.lines.map(\.line).filter { $0.hasPrefix("hostgit.location.refused") }
    }

    /// (a) The defect's condition and the fix. The chat folder is healthy, inside a root, its repository is recorded by
    /// nobody: the resolver itself says `pointer-mismatch` for it (the precondition, checked first). A sweep while the
    /// list is not published (three of them) runs no git: no refusal line, no notice, the artifact is still there, and
    /// the deferral is named in the log once.
    /// Revert (proof): the `guard HostGitTrust.isPublished` block at the top of `sweep()` removed: the folder is
    /// cleaned through the hardened call, which refuses it (`hostgit.location.refused repo=- verb=clean
    /// reason=pointer-mismatch`) and posts the `locationRefused` notice.
    @Test func aSweepBeforeTheProjectListIsPublishedRunsNoGitAndRaisesNoNotice() async throws {
        let lab = try await StartUpLab.make()
        defer { lab.repo.cleanup() }
        let chat = try await lab.chat("startup")

        // The real state: nothing recorded, inside the control base's root.
        #expect(HostGitTrust.override == nil)
        #expect(HostGitTrust.testTrustedPrefixes.isEmpty)
        let location = HostGitLocationResolver.checkWorkTree(chat.path, trust: HostGitTrust.current)
        guard case .failure(let reason) = location else {
            Issue.record("the chat folder was accepted before its project was published: \(location)")
            return
        }
        #expect(reason == .pointerMismatch)
        #expect(HostGitTrust.$testStartUpUnpublished.withValue(true) { !HostGitTrust.isPublished })

        let sweeper = lab.sweeper()
        let capture = HostGitLogCapture()
        await lab.sweep(sweeper, capture, startUp: true)
        await lab.sweep(sweeper, capture, startUp: true)
        await lab.sweep(sweeper, capture, startUp: true)

        #expect(lab.artifactExists(in: chat), "git ran in the chat folder before the list was published")
        #expect(capture.notices.isEmpty)
        #expect(Self.startUpRefusals(capture).isEmpty)
        // (c) One log line for the three deferred passes.
        #expect(await sweeper.deferLogLines == 1)
        #expect(await sweeper.skipLogLines == 0)
    }

}

private final class StartUpTrustOwner: Sendable {}
