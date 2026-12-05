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

    @Test func archivedSessionStillWaitsForItsInFlightTurn() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        try repo.write(".gitignore", "target/\n")
        try await repo.run(["add", ".gitignore"])
        try await repo.run(["commit", "-m", "ignore target"])

        let database = try GRDBMetadataStore(path: nil)
        let manager = GitWorktreeManager()
        let project = repo.project()
        try await database.saveProject(project)
        let id = SessionID.generate()
        let worktree = try await manager.create(
            for: id, in: project, base: "main", slug: "archived-running")
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let session = Session(
            id: id, projectID: project.id, backend: .codex, title: "archived running",
            status: .running, worktreePath: worktree.path, branch: worktree.branch,
            baseSHA: worktree.baseSHA, transcriptPath: "/tmp/archived-running.jsonl",
            archived: true, archivedAt: now, createdAt: now, updatedAt: now)
        try await database.saveSession(session)
        try repo.write("target/debug/app", "large", in: worktree.path)

        let sweeper = InactiveWorktreeArtifactSweeper(database: database, worktrees: manager)
        await sweeper.sweep()

        #expect(FileManager.default.fileExists(atPath: (worktree.path as NSString)
            .appendingPathComponent("target/debug/app")))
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

    private static func refusals(_ capture: HostGitLogCapture) -> [String] {
        capture.lines.map(\.line).filter { $0.hasPrefix("hostgit.location.refused") }
    }

    /// (a) The orphan is skipped with no git call (no refusal line, no notice, nothing cleaned), also by the sweeps after
    /// it. A pointer that changes while the session stays the same is looked at again at the next sweep (what the
    /// pointer says differs from the record): rewritten to another chat's EXISTING admin folder, it is the mismatch it
    /// is, reported once (`locationRefused`, reason `pointer-mismatch`, verb `clean`), nothing cleaned.
    /// Revert (proof): the `if let admin = Self.missingAdminFolder(ofWorktreeAt: path)` block in `sweep()` removed
    /// (the first part fails); the re-check at the top of the loop put back to `!Self.isAbsent(admin)` (the second part
    /// fails: a rewritten pointer stays unreported until the session changes).
    @Test func anOrphanedChatFolderIsSkippedWithoutGitAndLookedAtAgainWhenItsPointerChanges() async throws {
        let lab = try await OrphanLab.make()
        defer { lab.repo.cleanup() }
        let orphan = try await lab.chat("orphan")
        let other = try await lab.chat("other", save: false)
        try FileManager.default.removeItem(atPath: try lab.adminFolder(of: orphan.worktree))
        let sweeper = lab.sweeper()
        let capture = HostGitLogCapture()

        await lab.sweep(sweeper, capture)
        await lab.sweep(sweeper, capture)
        await lab.sweep(sweeper, capture)
        #expect(capture.notices.isEmpty)
        #expect(Self.refusals(capture).isEmpty)
        #expect(lab.artifactExists(in: orphan.worktree), "git ran in the orphaned folder")

        // The pointer is rewritten to a real mismatch, the session untouched: examined again at once, reported once.
        try lab.point(orphan.worktree, at: try lab.adminFolder(of: other.worktree))
        await lab.sweep(sweeper, capture)
        await lab.sweep(sweeper, capture)
        #expect(capture.notices.count == 1, "the rewritten pointer was not looked at again")
        #expect(capture.notices.first?.kind == .locationRefused)
        #expect(capture.notices.first?.detail == "pointer-mismatch")
        #expect(capture.notices.first?.verb == "clean")
        #expect(Self.refusals(capture) == ["hostgit.location.refused repo=- verb=clean reason=pointer-mismatch"])
        #expect(lab.artifactExists(in: orphan.worktree))
    }

    /// (a3) Scenario B of the review: the skipped chat's pointer is repaired to a DIFFERENT, healthy admin name while the
    /// old name stays missing and the session stays the same: the next sweep cleans the folder, with no notice.
    /// Revert (proof): the re-check at the top of the loop put back to `!Self.isAbsent(admin)` (the old name is still
    /// missing, so the folder is never looked at again).
    @Test func aSkippedChatFolderWhosePointerIsRepairedToAnotherHealthyNameIsCleaned() async throws {
        let lab = try await OrphanLab.make()
        defer { lab.repo.cleanup() }
        let chat = try await lab.chat("renamed")
        let admin = try lab.adminFolder(of: chat.worktree)
        let sweeper = lab.sweeper()
        let capture = HostGitLogCapture()
        let away = admin + ".away"
        try FileManager.default.moveItem(atPath: admin, toPath: away)

        await lab.sweep(sweeper, capture)
        await lab.sweep(sweeper, capture)
        #expect(lab.artifactExists(in: chat.worktree))

        // Re-added under another name: the old name stays missing.
        let renamed = admin + "1"
        try FileManager.default.moveItem(atPath: away, toPath: renamed)
        try lab.point(chat.worktree, at: renamed)
        await lab.sweep(sweeper, capture)
        #expect(!lab.artifactExists(in: chat.worktree), "the repaired folder was not cleaned")
        #expect(capture.notices.isEmpty)
        #expect(Self.refusals(capture).isEmpty)
    }

    /// (a4) At most one log line per skipped folder per process: the session changes again and again while its folder
    /// stays an orphan (so the skip is reached every time), one line. A NEW session that reuses the folder's path (the
    /// old one deleted) is a new folder to the log: its own line.
    /// Revert (proof): `if loggedOrphanSessions.insert(session.id).inserted {` in `sweep()` -> `if true {` (the first
    /// part fails); the record keyed by the folder path again (the second part fails).
    @Test func aSkippedChatFolderIsNamedInTheLogOncePerProcess() async throws {
        let lab = try await OrphanLab.make()
        defer { lab.repo.cleanup() }
        let orphan = try await lab.chat("logged")
        try FileManager.default.removeItem(atPath: try lab.adminFolder(of: orphan.worktree))
        let sweeper = lab.sweeper()
        let capture = HostGitLogCapture()

        await lab.sweep(sweeper, capture)
        #expect(await sweeper.skipLogLines == 1)
        for step in 1...3 {
            try await lab.save(orphan.session, updatedAt: lab.t0.addingTimeInterval(Double(step)))
            await lab.sweep(sweeper, capture)
        }
        #expect(await sweeper.skipLogLines == 1, "the same folder was logged again")

        try await lab.database.deleteSession(id: orphan.session.id)
        let successor = Session(
            id: SessionID.generate(), projectID: lab.project.id, backend: .codex, title: "successor",
            status: .awaitingInput, worktreePath: orphan.worktree.path, branch: orphan.worktree.branch,
            baseSHA: orphan.worktree.baseSHA, transcriptPath: "/tmp/successor.jsonl",
            createdAt: lab.t0, updatedAt: lab.t0.addingTimeInterval(10))
        try await lab.database.saveSession(successor)
        await lab.sweep(sweeper, capture)
        #expect(await sweeper.skipLogLines == 2, "a new session on a reused folder path was not logged")
        #expect(capture.notices.isEmpty)
    }

    /// (b) The admin folder is back (moved away, then back under its name): the next sweep cleans the folder, with no
    /// session change and no notice.
    /// Revert (proof): the `if let admin = orphanedAdminFolders[session.id], !Self.isAbsent(admin)` block at the top
    /// of the loop in `sweep()` removed.
    @Test func anOrphanedChatFolderIsCleanedOnceItsAdminFolderExistsAgain() async throws {
        let lab = try await OrphanLab.make()
        defer { lab.repo.cleanup() }
        let chat = try await lab.chat("returns")
        let admin = try lab.adminFolder(of: chat.worktree)
        let away = admin + ".away"
        try FileManager.default.moveItem(atPath: admin, toPath: away)
        let sweeper = lab.sweeper()
        let capture = HostGitLogCapture()

        await lab.sweep(sweeper, capture)
        await lab.sweep(sweeper, capture)
        #expect(lab.artifactExists(in: chat.worktree))

        try FileManager.default.moveItem(atPath: away, toPath: admin)
        await lab.sweep(sweeper, capture)
        #expect(!lab.artifactExists(in: chat.worktree), "the repaired folder was not cleaned")
        #expect(capture.notices.isEmpty)
        #expect(Self.refusals(capture).isEmpty)
    }

    /// (c) A pointer that names an EXISTING folder which is not this worktree's admin folder (here another worktree's,
    /// as a pointer an agent rewrote would) is refused as before: reason `pointer-mismatch`, one `locationRefused`
    /// notice for the `clean`, nothing cleaned.
    /// Revert (proof): `isAbsent(target) ? target : nil` in `missingAdminFolder` replaced by `target` (any pointer
    /// skipped).
    @Test func aPointerAtAnExistingForeignAdminFolderIsStillRefusedWithTheSameNotice() async throws {
        let lab = try await OrphanLab.make()
        defer { lab.repo.cleanup() }
        let victim = try await lab.chat("rewritten")
        let other = try await lab.chat("other", save: false)
        try lab.point(victim.worktree, at: try lab.adminFolder(of: other.worktree))
        let capture = HostGitLogCapture()

        await lab.sweep(lab.sweeper(), capture)

        #expect(capture.notices.count == 1)
        #expect(capture.notices.first?.kind == .locationRefused)
        #expect(capture.notices.first?.detail == "pointer-mismatch")
        #expect(capture.notices.first?.verb == "clean")
        #expect(Self.refusals(capture) == ["hostgit.location.refused repo=- verb=clean reason=pointer-mismatch"])
        #expect(lab.artifactExists(in: victim.worktree))
    }

    /// (d) A healthy worktree is cleaned as before, with no notice. A folder with no `.git` at all is left alone (H3,
    /// check 7): the default worktree base lies inside the project's folder, where the project's repository would be
    /// found in the folders above, so before this the artifact in the gitless folder was cleaned through that repository.
    /// Now `cleanBuildArtifacts` returns without running git (guard (i)); nothing is refused or reported either.
    /// Revert (proof): see (7a).
    @Test func healthyFolderIsCleanedAndGitlessFolderIsLeftAlone() async throws {
        let lab = try await OrphanLab.make()
        defer { lab.repo.cleanup() }
        let healthy = try await lab.chat("healthy")
        let gitless = try await lab.chat("gitless")
        try FileManager.default.removeItem(
            atPath: (gitless.worktree.path as NSString).appendingPathComponent(".git"))
        let capture = HostGitLogCapture()

        await lab.sweep(lab.sweeper(), capture)

        #expect(!lab.artifactExists(in: healthy.worktree))
        #expect(lab.artifactExists(in: gitless.worktree), "the gitless folder was cleaned")
        #expect(capture.notices.isEmpty)
        #expect(Self.refusals(capture).isEmpty)
    }

    /// (7a) A chat folder with NO `.git` entry, under a project repository whose `info/exclude` holds `.nucleic/` (what
    /// the app writes for a project it makes worktrees for), containing `bin/`, `build/`, `dist/` with files, a nested
    /// repository and an artifact-named file: from the project's repository every path in the folder is "ignored", so
    /// `git clean -ffdX` with the artifact pathspecs deletes them (the chat branch's tracked ones and uncommitted edits
    /// too). After the call and after a sweep every file is still there.
    /// Revert (proof): `cleanBuildArtifacts` at the base (both guards out) deletes them; with guard (i) alone out
    /// (the `lstat` closure of `cleanMayRun` returning `true`) this test still passes, guard (ii) holds the line.
    @Test func aChatFolderWithoutGitIsNeverCleanedThroughTheProjectsRepository() async throws {
        try await Self.gitlessFolderUnderTheProjectKeepsEverything(excludingTheNucleicFolder: true, projectIgnoresTheNames: false)
    }

    /// (7a') The same, the project's `.gitignore` naming `bin/`, `build/`, `dist/` and `*.o` as well.
    @Test func aChatFolderWithoutGitUnderTheNucleicExcludeAndProjectIgnoreRulesKeepsEverything() async throws {
        try await Self.gitlessFolderUnderTheProjectKeepsEverything(excludingTheNucleicFolder: true, projectIgnoresTheNames: true)
    }

    /// (7a'') The same with the project's `.gitignore` rules but no `.nucleic/` entry (a project the app did not exclude
    /// the folder in): the project's rules alone reach the folder.
    @Test func aChatFolderWithoutGitUnderProjectIgnoreRulesKeepsEverything() async throws {
        try await Self.gitlessFolderUnderTheProjectKeepsEverything(excludingTheNucleicFolder: false, projectIgnoresTheNames: true)
    }

    private static func gitlessFolderUnderTheProjectKeepsEverything(
        excludingTheNucleicFolder: Bool, projectIgnoresTheNames: Bool
    ) async throws {
        let lab = try await OrphanLab.make()
        defer { lab.repo.cleanup() }
        if projectIgnoresTheNames {
            try lab.repo.write(".gitignore", ".build/\nbin/\nbuild/\ndist/\n*.o\n")
        }
        if excludingTheNucleicFolder {
            let exclude = (lab.repo.root as NSString).appendingPathComponent(".git/info/exclude")
            let present = (try? String(contentsOfFile: exclude, encoding: .utf8)) ?? ""
            if !present.contains(".nucleic/") {
                try (present + (present.isEmpty || present.hasSuffix("\n") ? "" : "\n") + ".nucleic/\n")
                    .write(toFile: exclude, atomically: true, encoding: .utf8)
            }
        }
        let folder = (lab.repo.root as NSString).appendingPathComponent(".nucleic/worktrees/no-git-entry")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let files = [
            "bin/run.sh", "build/Makefile", "dist/app.js", "src/bin/tool", "src/main.swift",
            "build/vendor/lib/.git/HEAD", "build/vendor/lib/lib.c", "dist/nested/.git/HEAD", "notes.o",
        ]
        for file in files { try lab.repo.write(file, "keep \(file)\n", in: folder) }
        func everythingIsThere() -> [String] {
            files.filter { !FileManager.default.fileExists(atPath: (folder as NSString).appendingPathComponent($0)) }
        }
        let id = SessionID.generate()
        let session = Session(
            id: id, projectID: lab.project.id, backend: .codex, title: "no-git-entry",
            status: .awaitingInput, worktreePath: folder, branch: "main",
            baseSHA: String(repeating: "0", count: 40), transcriptPath: "/tmp/no-git-entry.jsonl",
            createdAt: lab.t0, updatedAt: lab.t0)
        try await lab.database.saveSession(session)
        let capture = HostGitLogCapture()

        try await HostGitNotices.$testCapture.withValue(capture) {
            try await lab.manager.cleanBuildArtifacts(
                in: Worktree(sessionID: id, path: folder, branch: "main", baseSHA: session.baseSHA!, createdAt: lab.t0))
        }
        #expect(everythingIsThere().isEmpty, "removed by the call: \(everythingIsThere())")

        await lab.sweep(lab.sweeper(), capture)
        #expect(everythingIsThere().isEmpty, "removed by the sweep: \(everythingIsThere())")
        #expect(capture.notices.isEmpty)
        #expect(refusals(capture).isEmpty)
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

    /// (b) Nothing was recorded by the deferred passes: once the list is published (the project recorded the way the
    /// store's `loadProjects()` does, by `HostGitTrust.merge(projects:by:)`, the owner alive), the very next sweep cleans
    /// the same folder, the session unchanged (a watermark left by a deferred pass would have kept it), with no notice
    /// and no further log line about a deferral.
    /// Revert (proof): the guard removed (the first part of (a) fails); a watermark set in the deferred branch (this
    /// fails: the folder is not cleaned).
    @Test func theNextSweepAfterThePublishCleansTheSameFolder() async throws {
        let lab = try await StartUpLab.make()
        defer { lab.repo.cleanup() }
        let chat = try await lab.chat("published-later")
        let sweeper = lab.sweeper()
        let capture = HostGitLogCapture()

        await lab.sweep(sweeper, capture, startUp: true)
        #expect(lab.artifactExists(in: chat))

        lab.publish()
        let accepted = HostGitLocationResolver.checkWorkTree(chat.path, trust: HostGitTrust.current)
        guard case .success = accepted else {
            Issue.record("the folder is still refused after the project was published: \(accepted)")
            return
        }
        await lab.sweep(sweeper, capture, startUp: false)

        #expect(!lab.artifactExists(in: chat), "the folder was not cleaned by the first sweep after the publish")
        #expect(capture.notices.isEmpty)
        #expect(Self.startUpRefusals(capture).isEmpty)
        #expect(await sweeper.deferLogLines == 1)
    }

    /// (d) Control: with the list published from the start nothing changes. The existing tests of this file are that
    /// control: they sweep with no seam bound in a test process (`isPublished` is true there), and their expectations
    /// (cleaned after the turn ends, kept while it runs, refusals and notices of the orphan rules) are untouched. Here
    /// one more, with the list really published before the first sweep: cleaned, no deferral line.
    @Test func withTheListPublishedFromTheStartTheFirstSweepCleans() async throws {
        let lab = try await StartUpLab.make()
        defer { lab.repo.cleanup() }
        let chat = try await lab.chat("published-first")
        lab.publish()
        let sweeper = lab.sweeper()
        let capture = HostGitLogCapture()

        await lab.sweep(sweeper, capture, startUp: false)

        #expect(!lab.artifactExists(in: chat))
        #expect(capture.notices.isEmpty)
        #expect(await sweeper.deferLogLines == 0)
    }

    /// The property itself. Release: `isPublished` is exactly `HostGitTrust.override != nil ||
    /// HostGitTrustOwners.shared.liveUnion() != nil`; that cannot be run here, because a debug test run adds the test
    /// clauses (a test process, test prefixes). What this runs: the seam wins over everything that is true, and without
    /// the seam a test process counts as published.
    @Test func isPublishedFollowsItsRuleAndTheSeamWinsOverEverything() {
        TestProcessGuards.install()
        #expect(HostGitTrust.isPublished, "a test process that never publishes must not be held back")
        let base = HostGitTrustSnapshot.initial(
            controlBase: ProjectCloner.controlBase, sessionsRoot: NucleicPaths.storageLocations.sessions.path)
        #expect(HostGitTrust.$override.withValue(base) { HostGitTrust.isPublished })
        HostGitTrust.$testStartUpUnpublished.withValue(true) {
            #expect(!HostGitTrust.isPublished)
            HostGitTrust.$override.withValue(base) {
                HostGitTrust.$testTrustedPrefixes.withValue([ProjectCloner.controlBase + "/nucleic-tests-"]) {
                    #expect(!HostGitTrust.isPublished, "an override and test prefixes still count as start-up under the seam")
                }
            }
            let owner = StartUpTrustOwner()
            HostGitTrust.publish(base, by: owner)
            withExtendedLifetime(owner) { #expect(!HostGitTrust.isPublished, "a live owner still counts as start-up under the seam") }
        }
        #expect(HostGitTrust.isPublished)
    }
}

private final class StartUpTrustOwner: Sendable {}
