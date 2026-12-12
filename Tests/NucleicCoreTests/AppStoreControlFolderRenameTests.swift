// A Nucleic Control project's folder follows its name: `AppStore.renameProject` renames `<control base>/<folder>` to
// `Slug.sanitize(name)` by one exclusive rename in the held control base (`ProjectRelocator.renameFolderInPlace`), then
// repairs git's worktree links and rewrites the stored paths. Projects live directly in the test process's own
// (redirected) control base under unique names; never the real one. POSIX only: links and descriptors.
#if !os(Windows)
import Foundation
@_spi(HostSafety) import HydrangeaHostSafety
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@testable import NucleicCore

private let renameNow = Date(timeIntervalSince1970: 1_700_000_000)

@MainActor
@Suite(
    "AppStore.renameProject — a Nucleic Control project's folder follows its name",
    .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct AppStoreControlFolderRenameTests {
    /// A unique tag and a repository directly in the control base, removed (with anything named after the tag) at the end.
    private struct Fixture {
        let tag: String
        let base: String
        let root: String

        init(folderPrefix: String = "rn-src-", uppercase: Bool = false) async throws {
            TestProcessGuards.install()
            tag = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
            base = GitWorktreeManager.canonical(ProjectCloner.controlBase)
            try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
            root = base + "/nucleic-tests-" + (uppercase ? (folderPrefix + tag).uppercased() : folderPrefix + tag)
            let git = GitRunner()
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            try await git.checked(["init", "-b", "main"], in: root)
            try await git.checked(["config", "user.name", "Nucleic Test"], in: root)
            try await git.checked(["config", "user.email", "test@nucleic.invalid"], in: root)
            try await git.checked(["config", "commit.gpgsign", "false"], in: root)
            try "# rename\n".write(toFile: root + "/README.md", atomically: true, encoding: .utf8)
            try await git.checked(["add", "-A"], in: root)
            try await git.checked(["commit", "-m", "initial"], in: root)
        }

        func path(_ name: String) -> String { base + "/" + name }

        /// The control base's entries that carry this fixture's tag, in any case.
        func entries() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: base)) ?? [])
                .filter { $0.lowercased().contains(tag) }.sorted()
        }

        func cleanup() {
            for entry in entries() { try? FileManager.default.removeItem(atPath: path(entry)) }
        }
    }

    private func makeStore(transcripts: String) -> AppStore {
        AppStore(
            database: try! GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: { renameNow }),
            transcriptsDir: URL(fileURLWithPath: transcripts, isDirectory: true), now: { renameNow }
        ) { session in
            let worktree = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be-rename", model: "m", cwd: worktree, toolNames: ["Write"])))
                try? "by agent\n".write(
                    toFile: (worktree as NSString).appendingPathComponent("made.txt"), atomically: true, encoding: .utf8)
                e.emit(.fileChange(FileChange(path: "made.txt", kind: .add)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
    }

    private func transcripts(_ f: Fixture) -> String {
        (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-rn-\(f.tag)-transcripts")
    }

    /// The success path: the folder takes the new name's slug, the chat's worktree moves with it and is relinked (git
    /// works in it and the repository lists it), every stored path names the new place, and the old name is gone.
    @Test(.timeLimit(.minutes(3))) func theFolderFollowsTheNameAndTheChatsWorktreeIsRelinked() async throws {
        let f = try await Fixture()
        defer { f.cleanup(); try? FileManager.default.removeItem(atPath: transcripts(f)) }
        let store = makeStore(transcripts: transcripts(f))
        let project = try #require(await store.addProject(name: "rn src \(f.tag)", rootPath: f.root, defaultBranch: "main"))
        #expect(project.isNucleicControlled)
        let sessionID = try await store.createSession(in: project, title: "make a file", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()
        let oldWorktree = try #require(await store.sessions(for: project.id).first?.worktreePath)
        #expect(oldWorktree.hasPrefix(f.root + "/"))

        await store.renameProject(project.id, to: "Nucleic Tests Renamed \(f.tag)")

        #expect(store.lastError == nil, "\(store.lastError ?? "")")
        let newRoot = f.path("nucleic-tests-renamed-\(f.tag)")
        let renamed = try #require(store.project(project.id))
        #expect(renamed.name == "Nucleic Tests Renamed \(f.tag)")
        #expect(GitWorktreeManager.canonical(renamed.rootPath) == newRoot)
        #expect(renamed.isNucleicControlled)
        #expect(f.entries() == ["nucleic-tests-renamed-\(f.tag)"])
        #expect(FileManager.default.fileExists(atPath: newRoot + "/README.md"))

        let newWorktree = try #require(await store.sessions(for: project.id).first?.worktreePath)
        #expect(newWorktree.hasPrefix(newRoot + "/"), "\(newWorktree)")
        #expect(FileManager.default.fileExists(atPath: newWorktree + "/made.txt"))
        #expect(try await GitRunner().run(["status", "--porcelain"], in: newWorktree).ok)
        let listed = try await GitRunner().run(["worktree", "list", "--porcelain"], in: newRoot)
        // By folder names: git prints the paths in the spelling it was given (`/private/var` or `/var`).
        let chatFolder = (newWorktree as NSString).lastPathComponent
        #expect(listed.stdout.contains("/nucleic-tests-renamed-\(f.tag)/.nucleic/worktrees/\(chatFolder)\n"),
                "\(listed.stdout)")
        #expect(!listed.stdout.contains("/nucleic-tests-rn-src-\(f.tag)"), "\(listed.stdout)")
    }

    /// A taken name gets the next free suffix, as a new folder would; a name whose slug the folder already has changes
    /// nothing.
    @Test(.timeLimit(.minutes(2))) func aTakenNameGetsASuffixAndAMatchingFolderStays() async throws {
        let f = try await Fixture()
        defer { f.cleanup(); try? FileManager.default.removeItem(atPath: transcripts(f)) }
        try FileManager.default.createDirectory(atPath: f.path("nucleic-tests-taken-\(f.tag)"), withIntermediateDirectories: false)
        let store = makeStore(transcripts: transcripts(f))
        let project = try #require(await store.addProject(name: "rn src \(f.tag)", rootPath: f.root, defaultBranch: "main"))

        await store.renameProject(project.id, to: "nucleic tests taken \(f.tag)")
        #expect(store.lastError == nil, "\(store.lastError ?? "")")
        #expect(GitWorktreeManager.canonical(try #require(store.project(project.id)).rootPath) == f.path("nucleic-tests-taken-\(f.tag)-2"))

        await store.renameProject(project.id, to: "Nucleic Tests Taken \(f.tag)")  // same slug as the taken folder: keeps `-2`
        #expect(store.lastError == nil)
        #expect(GitWorktreeManager.canonical(try #require(store.project(project.id)).rootPath) == f.path("nucleic-tests-taken-\(f.tag)-2"))
        #expect(f.entries() == ["nucleic-tests-taken-\(f.tag)", "nucleic-tests-taken-\(f.tag)-2"])
    }

    /// A name that differs from the folder only in case renames it (through a temporary name on a case-insensitive
    /// volume, where the two spellings are the same folder): the folder ends with exactly the slug's spelling.
    @Test(.timeLimit(.minutes(2))) func aCaseOnlyDifferenceIsRenamed() async throws {
        let f = try await Fixture(folderPrefix: "rn-case-", uppercase: true)
        defer { f.cleanup(); try? FileManager.default.removeItem(atPath: transcripts(f)) }
        let store = makeStore(transcripts: transcripts(f))
        let project = try #require(await store.addProject(name: "rn case \(f.tag)", rootPath: f.root, defaultBranch: "main"))

        await store.renameProject(project.id, to: "nucleic tests rn case \(f.tag)")

        #expect(store.lastError == nil, "\(store.lastError ?? "")")
        #expect(f.entries() == ["nucleic-tests-rn-case-\(f.tag)"])
        #expect(GitWorktreeManager.canonical(try #require(store.project(project.id)).rootPath) == f.path("nucleic-tests-rn-case-\(f.tag)"))
    }

    /// A Control project whose folder is not directly in the control base keeps its folder; only the name changes.
    @Test(.timeLimit(.minutes(2))) func aFolderDeeperInTheControlBaseIsLeftAlone() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(transcripts: (repo.container as NSString).appendingPathComponent("transcripts"))
        let project = try #require(await store.addProject(name: "deep", rootPath: repo.root, defaultBranch: "main"))
        #expect(project.isNucleicControlled)

        await store.renameProject(project.id, to: "Deeper Still")

        #expect(store.lastError == nil)
        #expect(store.project(project.id)?.name == "Deeper Still")
        #expect(store.project(project.id)?.rootPath == repo.root)
        #expect(FileManager.default.fileExists(atPath: repo.root + "/README.md"))
    }

    /// The rename never goes over anything at the new name, a link an agent planted included (`EEXIST`, nothing moved),
    /// and refuses a folder that is no longer the one identified (`ESTALE`).
    @Test func theInPlaceRenameNeverReplacesAnEntryOrRenamesAnotherFolder() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let identity = try #require(ProjectRelocator.folderIdentity(f.root))
        let outside = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-rn-out-\(f.tag)")
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: outside) }
        try FileManager.default.createSymbolicLink(atPath: f.path("link-\(f.tag)"), withDestinationPath: outside)
        let from = (f.root as NSString).lastPathComponent

        #expect(ProjectRelocator.inPlaceRenameTarget(parent: f.base, name: "link-\(f.tag)", expected: identity) == .taken)
        #expect(throws: SessionFileOpen.Failure.self) {
            try ProjectRelocator.renameFolderInPlace(parent: f.base, from: from, to: "link-\(f.tag)", expected: identity)
        }
        #expect(FileManager.default.fileExists(atPath: f.root + "/README.md"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside).isEmpty)

        try FileManager.default.createDirectory(atPath: f.path("other-\(f.tag)"), withIntermediateDirectories: false)
        #expect(throws: SessionFileOpen.Failure.self) {
            try ProjectRelocator.renameFolderInPlace(
                parent: f.base, from: "other-\(f.tag)", to: "free-\(f.tag)", expected: identity)
        }
        #expect(FileManager.default.fileExists(atPath: f.path("other-\(f.tag)")))
        #expect(!FileManager.default.fileExists(atPath: f.path("free-\(f.tag)")))
    }
}
#endif
