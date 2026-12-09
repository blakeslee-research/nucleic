import Foundation
import Testing

@testable import NucleicCore

/// Autoship in a repository that has a populated submodule. The merge the app makes on the target checkout is not a
/// fast-forward, so git would run `stash create` first, which starts `git status` inside the submodule under the
/// submodule's own config. The runner's merge gate used to refuse that outright, so every ship of such a project failed.
@Suite("Autoship in a repository with a submodule", .hostGitTestTrust)
struct AutoshipSubmoduleTests {
    private func manager() -> GitWorktreeManager {
        GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
    }

    /// A repo whose `main` holds a populated submodule `sm` whose own config defines a clean filter that appends to the
    /// returned marker file, and a stat-dirty `f.txt` (any `status` inside the submodule runs the filter).
    private func repoWithSubmodule() async throws -> (repo: GitTestRepo, marker: String) {
        let repo = try await GitTestRepo()
        let library = (repo.container as NSString).appendingPathComponent("lib")
        try FileManager.default.createDirectory(atPath: library, withIntermediateDirectories: true)
        try await repo.plain(["init", "-q", "-b", "main"], in: library)
        try repo.write("f.txt", "hi\n", in: library)
        try repo.write(".gitattributes", "f.txt filter=mk\n", in: library)
        try await repo.plain(["add", "-A"], in: library)
        try await repo.plain(["commit", "-q", "-m", "lib"], in: library)
        #expect(try await repo.plain(["-c", "protocol.file.allow=always", "submodule", "add", "-q", library, "sm"]) == 0)
        #expect(try await repo.plain(["commit", "-q", "-m", "add submodule"]) == 0)
        let marker = (repo.container as NSString).appendingPathComponent("marker")
        let script = (repo.container as NSString).appendingPathComponent("clean.sh")
        try repo.write("clean.sh", "#!/bin/sh\necho ran >> '\(marker)'\ncat\n", in: repo.container)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        let sm = (repo.root as NSString).appendingPathComponent("sm")
        #expect(try await repo.plain(["config", "filter.mk.clean", script], in: sm) == 0)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)],
            ofItemAtPath: (sm as NSString).appendingPathComponent("f.txt"))
        return (repo, marker)
    }

    @Test(arguments: [IntegrationStrategy.squash, .merge, .rebase])
    func shipLandsAndNeverRunsGitInsideTheSubmodule(strategy: IntegrationStrategy) async throws {
        let (repo, marker) = try await repoWithSubmodule()
        defer { repo.cleanup() }
        let manager = manager()
        let project = repo.project()
        let session = SessionID(rawValue: "s1")
        let wt = try await manager.create(for: session, in: project, base: "main", slug: "first")
        try repo.write("feature.txt", "work\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "work"))

        let result = try await manager.integrate(wt, in: project, into: "main", strategy: strategy, message: nil)
        guard case .clean(_, let commit) = result else {
            Issue.record("expected a clean landing, got \(result)")
            return
        }
        #expect(try await repo.revParse("HEAD") == commit)
        #expect(repo.read("feature.txt") == "work\n")
        // The submodule entry is untouched and the filter in its own config never ran.
        #expect(FileManager.default.fileExists(atPath: marker) == false)
        let tree = try await repo.run(["ls-tree", "HEAD", "--", "sm"]).stdout
        #expect(tree.hasPrefix("160000 commit"))
        try await expectNoLeftoverMark(repo)
    }

    /// The target checkout has an uncommitted tracked change and an untracked file: autoship sets them aside in a stash
    /// (`stash push` on the checked copy), merges, and restores them. None of it may run git inside the submodule, and
    /// the user's changes come back.
    @Test(arguments: [IntegrationStrategy.squash, .merge])
    func dirtyTargetIsSetAsideAndRestoredWithoutEnteringTheSubmodule(strategy: IntegrationStrategy) async throws {
        let (repo, marker) = try await repoWithSubmodule()
        defer { repo.cleanup() }
        let manager = manager()
        let project = repo.project()
        let session = SessionID(rawValue: "s1")
        let wt = try await manager.create(for: session, in: project, base: "main", slug: "first")
        try repo.write("feature.txt", "work\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "work"))
        try repo.write("README.md", "# test repo\nlocal edit\n")
        try repo.write("scratch.txt", "mine\n")

        let result = try await manager.integrate(wt, in: project, into: "main", strategy: strategy, message: nil)
        guard case .clean = result else {
            Issue.record("expected a clean landing, got \(result)")
            return
        }
        #expect(repo.read("feature.txt") == "work\n")
        #expect(repo.read("README.md") == "# test repo\nlocal edit\n")
        #expect(repo.read("scratch.txt") == "mine\n")
        #expect(FileManager.default.fileExists(atPath: marker) == false)
        try await expectNoLeftoverMark(repo)
    }

    /// A user's own `skip-worktree` on a gitlink is not the app's to clear.
    @Test func aMarkTheUserSetStays() async throws {
        let (repo, _) = try await repoWithSubmodule()
        defer { repo.cleanup() }
        let manager = manager()
        let project = repo.project()
        let session = SessionID(rawValue: "s1")
        let wt = try await manager.create(for: session, in: project, base: "main", slug: "first")
        try repo.write("feature.txt", "work\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "work"))
        #expect(try await repo.plain(["update-index", "--skip-worktree", "--", "sm"]) == 0)

        let result = try await manager.integrate(wt, in: project, into: "main", strategy: .squash, message: nil)
        guard case .clean = result else {
            Issue.record("expected a clean landing, got \(result)")
            return
        }
        let listing = try await repo.run(["ls-files", "-v", "--", "sm"]).stdout
        #expect(listing.hasPrefix("S "))
    }

    /// No gitlink of the repository's own index keeps the mark the app sets on its checked copy.
    private func expectNoLeftoverMark(_ repo: GitTestRepo) async throws {
        let listing = try await repo.run(["ls-files", "-v", "--", "sm"]).stdout
        #expect(listing.hasPrefix("H "), "the index must not keep the app's skip-worktree mark: \(listing)")
    }
}
