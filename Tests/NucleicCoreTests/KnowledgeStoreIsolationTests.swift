import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// The test process must never create or hold a project's `knowledge.sqlite` under the owner's
/// real `~/Library/Application Support/Nucleic/projects/`.
///
/// `KnowledgeStoreManager.shared` is what AppStore, the misroute check and the Obsidian sync all
/// reach for, and it used to default to the real tree: a full Darwin run opened 308 graphs there
/// (three descriptors each, never closed) and left them on the owner's Mac. The test bundle now
/// roots the manager in a per-process temp directory (`TestProcessGuards.knowledgeRoot`) and
/// closes what a test's AppStore opened (`AppStore.stopForTesting`).
@Suite("Knowledge store isolation", .isolatedContainerSettings)
@MainActor
struct KnowledgeStoreIsolationTests {
    /// True when `path` lies at or below `directory`.
    private func isBeneath(_ path: String, _ directory: URL) -> Bool {
        let base = directory.standardizedFileURL.path
        return path == base || path.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }

    /// Every place the owner's real project data could live: the Nucleic data root and the raw
    /// Application Support directory it hangs off.
    private var realTrees: [URL] {
        var trees = [NucleicPaths.dataRoot, NucleicPaths.projectsDirectory]
        if let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first {
            trees.append(support.appendingPathComponent("Nucleic", isDirectory: true))
        }
        return trees
    }

    @Test func theTestProcessRootsTheKnowledgeManagerInATempDirectory() {
        TestProcessGuards.install()
        let root = TestProcessGuards.knowledgeRoot
        #expect(KnowledgeStoreManager.processRootDirectory == root.standardizedFileURL)
        for real in realTrees {
            #expect(!isBeneath(root.path, real), "\(root.path) is under the real tree \(real.path)")
        }
    }

    @Test func aFreshManagerFollowsTheProcessRootAndAnInstanceRootWins() async throws {
        TestProcessGuards.install()
        let id = ProjectID(rawValue: UUID().uuidString)
        let manager = KnowledgeStoreManager()

        // No instance root: the process root decides.
        let inherited = await manager.databasePath(for: id)
        #expect(isBeneath(inherited, TestProcessGuards.knowledgeRoot))
        #expect(inherited.hasSuffix("/projects/\(id.rawValue)/knowledge.sqlite"))

        // An explicit instance root outranks it, and clearing that root falls back to the process
        // root — never to the real Application Support tree.
        let explicit = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("knowledge-isolation-\(UUID().uuidString)", isDirectory: true)
        await manager.setRootDirectory(explicit)
        let underExplicit = await manager.databasePath(for: id)
        #expect(isBeneath(underExplicit, explicit))
        await manager.setRootDirectory(nil)
        let cleared = await manager.databasePath(for: id)
        #expect(cleared == inherited)
    }

    @Test func closeAllAndEvictReleaseTheStoresButKeepTheFiles() async throws {
        TestProcessGuards.install()
        let kept = ProjectID(rawValue: UUID().uuidString)
        let evicted = ProjectID(rawValue: UUID().uuidString)
        let manager = KnowledgeStoreManager()
        let first = try await manager.store(for: kept)
        _ = try await manager.store(for: evicted)

        // Eviction drops only the named project, and the next request reopens a distinct handle.
        await manager.evictStores(for: [evicted])
        #expect(try await manager.store(for: kept) === first)

        await manager.closeAll()
        let reopened = try await manager.store(for: kept)
        #expect(reopened !== first)
        let keptPath = await manager.databasePath(for: kept)
        let evictedPath = await manager.databasePath(for: evicted)
        #expect(FileManager.default.fileExists(atPath: keptPath))
        #expect(FileManager.default.fileExists(atPath: evictedPath))
        // Idempotent on an already-empty cache.
        await manager.closeAll()
        await manager.closeAll()
    }

    @Test func anAppStoreCreatesItsKnowledgeGraphUnderTheTempRootNotApplicationSupport() async throws {
        TestProcessGuards.install()
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let temp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("knowledge-isolation-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(),
            transcriptsDir: temp.appendingPathComponent("transcripts", isDirectory: true)
        ) { _ in ScriptedBackend { _, _ in } }
        let project = try #require(await store.addProject(
            name: "isolation", rootPath: repo.root, defaultBranch: "main"))

        // The viewer's data source materializes the project's `knowledge.sqlite`; the session
        // wiring resolves the very same store lazily, so this is the path every AppStore uses.
        _ = try await store.knowledgeGraphSnapshot(for: project.id)
        let path = await KnowledgeStoreManager.shared.databasePath(for: project.id)

        #expect(FileManager.default.fileExists(atPath: path))
        #expect(path.hasSuffix("/projects/\(project.id.rawValue)/knowledge.sqlite"))
        for real in realTrees {
            #expect(!isBeneath(path, real), "\(path) is under the real tree \(real.path)")
        }
        // `KnowledgeExposureTests` briefly redirects the shared manager to its own temp tree, so
        // the file may legitimately be under that one rather than the process root; either way it
        // is under the temporary directory.
        #expect(isBeneath(path, URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)))

        await store.stopForTesting()
        // Stopping evicts this store's graph from the shared cache; the file stays on disk.
        #expect(FileManager.default.fileExists(atPath: path))
        // Idempotent.
        await store.stopForTesting()
    }

    @Test func aManagerWithNoRootsResolvesTheShippedDefaultDirectory() {
        let id = ProjectID(rawValue: UUID().uuidString)
        // Resolved through the static seam: dropping the process-global root here would let
        // tests running in parallel resolve (and create files) under the real Application Support.
        let resolved = KnowledgeStoreManager.projectDirectory(
            for: id, instanceRoot: nil, processRoot: nil)
        #expect(resolved == NucleicPaths.projectDataDirectory(for: id.rawValue))
    }
}
