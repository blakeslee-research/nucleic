// H3 fix round 6d, W5b items 2 and 4 (delta review 7 F8, honest-use review H2-8, and the remembered-roots file):
// - the recovery list never shows text a journal record holds as the app's words: it is labelled
//   ("recorded in the repository: “…”"), bounded, escaped, and kept out of the public log;
// - a record that failed the app's checks is listed with the groundwork's text and a Discard action, which removes
//   exactly that file through a descriptor of the journal folder, never through a link, after checking it is still the
//   file that was listed;
// - the remembered-roots file in its three states: absent (normal), intact, damaged (moved aside, noticed, no project
//   exempt until the app is relaunched).
// Temporary folders only: `GitTestRepo` repositories, and a data root of the test's own for the remembered-roots file.
#if DEBUG && !os(Windows)
import Foundation
import HydrangeaProtocol
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore
@_spi(HostSafety) import HydrangeaHostSafety

@MainActor
@Suite("Recovery list: recorded text, rejected records and Discard", .serialized, .isolatedContainerSettings)
struct GitRecoveryTextsTests {

    // MARK: records

    // MARK: F8: a record's words are never the app's

    // MARK: H2-8: a rejected record is listed, and Discard removes exactly it

    private struct Journal {
        let repo: GitTestRepo
        let journal: GitOperationJournal

        init() async throws {
            repo = try await GitTestRepo()
            let identity = try #require(await GitOperationSafety.identity(of: repo.root, git: repo.git))
            journal = GitOperationJournal(commonDir: identity.commonDir)
            try FileManager.default.createDirectory(atPath: journal.directory, withIntermediateDirectories: true)
        }

        func path(_ name: String) -> String { (journal.directory as NSString).appendingPathComponent(name) }
        func plant(_ name: String, _ bytes: String) throws {
            try Data(bytes.utf8).write(to: URL(fileURLWithPath: path(name)))
        }
        func exists(_ path: String) -> Bool {
            var info = stat()
            return lstat(path, &info) == 0
        }
        func scan() async -> GitRecoveryScanner.Result {
            await GitRecoveryScanner.scan(repositories: [repo.root], git: repo.git)
        }
    }

    private func makeStore(_ journal: Journal) throws -> AppStore {
        AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(),
            transcriptsDir: URL(fileURLWithPath: journal.repo.container).appendingPathComponent("transcripts")
        ) { _ in ScriptedBackend { _, _ in } }
    }

    /// Discard removes exactly the listed record, through the store's action: a second rejected record, the first one's
    /// lock file, a file of the repository and the user's own files are all as they were; the item leaves the list, and
    /// the next scan no longer lists it. Nothing runs in git (refs and HEAD are the same).
    @Test func discardRemovesOnlyTheListedRecord() async throws {
        let f = try await Journal()
        defer { f.repo.cleanup() }
        try f.plant("junk-a.json", "{ nope")
        try f.plant("junk-a.lock", "")
        try f.plant("junk-b.json", "{ nope too")
        let headBefore = try await f.repo.revParse("HEAD")
        let readme = f.repo.read("README.md")
        let result = await f.scan()
        let store = try makeStore(f)
        store.gitRecovery.items = result.items
        #expect(store.gitRecovery.items.count == 2)

        let removed = await store.discardRejectedGitRecoveryRecord(f.path("junk-a.json"))
        #expect(removed)
        #expect(!f.exists(f.path("junk-a.json")))
        #expect(f.exists(f.path("junk-a.lock")))
        #expect(f.exists(f.path("junk-b.json")))
        #expect(store.gitRecovery.items.map(\.id) == [f.path("junk-b.json")])
        #expect(try await f.repo.revParse("HEAD") == headBefore)
        #expect(f.repo.read("README.md") == readme)
        #expect(await f.scan().items.map(\.id) == [f.path("junk-b.json")])
        // Anything that is not a listed Discard item is refused.
        #expect(await store.discardRejectedGitRecoveryRecord(f.path("junk-a.json")) == false)
        #expect(await store.discardRejectedGitRecoveryRecord("/etc/hosts") == false)
    }

    /// A link planted at the record's name AFTER it was listed is not followed and not removed: the entry is no longer
    /// the listed one (device and inode differ), so Discard refuses (the list is stale), and what the link names is
    /// untouched. Without the identity check the unlink would have removed the planted entry; without `AT_SYMLINK_NOFOLLOW`
    /// the check would have looked at the target.
    @Test func aLinkPlantedAfterListingIsNotFollowed() async throws {
        let f = try await Journal()
        defer { f.repo.cleanup() }
        try f.plant("junk-c.json", "{ nope")
        let victim = f.repo.container + "/victim.json"
        try Data("precious".utf8).write(to: URL(fileURLWithPath: victim))
        let result = await f.scan()
        let item = try #require(result.items.first)
        let listed = try #require(item.discardListed)

        try FileManager.default.removeItem(atPath: f.path("junk-c.json"))
        try FileManager.default.createSymbolicLink(atPath: f.path("junk-c.json"), withDestinationPath: victim)
        #expect(throws: SessionFileOpen.Failure.self) {
            try f.journal.discardRejectedRecord(atPath: item.id, listed: listed)
        }
        #expect(f.exists(f.path("junk-c.json")))
        #expect(try Data(contentsOf: URL(fileURLWithPath: victim)) == Data("precious".utf8))

        let store = try makeStore(f)
        store.gitRecovery.items = [item]
        #expect(await store.discardRejectedGitRecoveryRecord(item.id) == false)
        #expect(store.gitRecovery.items.count == 1)
        #expect(try Data(contentsOf: URL(fileURLWithPath: victim)) == Data("precious".utf8))
    }

}

// MARK: - The remembered-roots file in its three states

@MainActor
@Suite("Remembered roots file: absent, intact, damaged", .serialized, .isolatedContainerSettings)
struct RememberedRootsFileStateTests {
    private struct Scratch {
        let base: URL
        var dataRoot: URL { base.appendingPathComponent("data", isDirectory: true) }
        var folder: URL { dataRoot.appendingPathComponent("host-git", isDirectory: true) }
        var file: URL { folder.appendingPathComponent("remembered-roots.json") }

        init() throws {
            base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("remembered-roots-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: base) }
        func names() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        }
        /// The `host-git` folder as the app makes it (0700, whatever the process's umask), for a test that writes into
        /// it by hand (round 6e: the loader trusts only a folder others cannot write).
        func makeFolder() throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard chmod(folder.path, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        }
    }

    /// Round 6e (review C-11): the loader trusts the file and its folder only when they are a regular file and a real
    /// directory of the user's that others cannot write. A file others can write, or a link in the file's place, is
    /// moved aside (the link as an entry: its target is untouched and never read); a folder others can write, or a link
    /// in the folder's place, is damaged with nothing read, moved or written there. Fails before this round (all were
    /// read through as an intact file).
    ///
    /// Integration round 5a (class T): the 6e wiring step (item 6) repairs wider permission bits on the user's OWN file
    /// and folder to 0600 and 0700 through their descriptors instead of declaring damage (the app's own creators never
    /// make them wider; an older build or a hand-made folder may). So the two "others can write" cases now state the
    /// repair; a link in either place stays damaged (a folder that is not the user's, and a file that does not parse,
    /// are damaged too: the latter is `aDamagedFileIsMovedAsideAndTheStateStandsUntilItIsRemoved`).
    @Test func aFileOrFolderOthersCanWriteOrALinkIsDamaged() throws {
        let honest = Data("{\"version\":1,\"roots\":[\"/code/removed\"]}".utf8)
        func mode(_ url: URL) -> mode_t {
            var info = stat()
            return stat(url.path, &info) == 0 ? info.st_mode & 0o777 : 0
        }

        // A file of the user's that others can write: repaired to 0600, read, nothing moved aside.
        let writable = try Scratch()
        defer { writable.remove() }
        try writable.makeFolder()
        try honest.write(to: writable.file)
        #expect(chmod(writable.file.path, 0o666) == 0)
        let fromWritable = AppStore.loadHostGitRememberedRootsChecked(dataRoot: writable.dataRoot)
        #expect(!fromWritable.damaged && fromWritable.roots == ["/code/removed"])
        #expect(mode(writable.file) == 0o600)
        #expect(!writable.names().contains { $0.hasPrefix("remembered-roots.json.damaged-") })

        // A link in the file's place: moved aside as an entry, its target untouched.
        let linked = try Scratch()
        defer { linked.remove() }
        try linked.makeFolder()
        let target = linked.base.appendingPathComponent("elsewhere.json")
        try honest.write(to: target)
        try FileManager.default.createSymbolicLink(at: linked.file, withDestinationURL: target)
        let fromLink = AppStore.loadHostGitRememberedRootsChecked(dataRoot: linked.dataRoot)
        #expect(fromLink.damaged && fromLink.roots.isEmpty)
        #expect(try Data(contentsOf: target) == honest)

        // A folder of the user's that others can write: repaired to 0700, the file read, nothing moved aside; a write works.
        let open = try Scratch()
        defer { open.remove() }
        try open.makeFolder()
        try honest.write(to: open.file)
        #expect(chmod(open.folder.path, 0o777) == 0)
        let fromOpen = AppStore.loadHostGitRememberedRootsChecked(dataRoot: open.dataRoot)
        #expect(!fromOpen.damaged && fromOpen.roots == ["/code/removed"] && fromOpen.setAside.isEmpty)
        #expect(mode(open.folder) == 0o700)
        #expect(open.names() == ["remembered-roots.json"])
        #expect(AppStore.storeHostGitRememberedRoots(["/code/x"], dataRoot: open.dataRoot))

        // A link in the folder's place: damaged, nothing read.
        let folderLink = try Scratch()
        defer { folderLink.remove() }
        let real = folderLink.base.appendingPathComponent("real-host-git", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        #expect(chmod(real.path, 0o700) == 0)
        try honest.write(to: real.appendingPathComponent("remembered-roots.json"))
        try FileManager.default.createSymbolicLink(at: folderLink.folder, withDestinationURL: real)
        let fromFolderLink = AppStore.loadHostGitRememberedRootsChecked(dataRoot: folderLink.dataRoot)
        #expect(fromFolderLink.damaged && fromFolderLink.roots.isEmpty)
    }

}
#endif
