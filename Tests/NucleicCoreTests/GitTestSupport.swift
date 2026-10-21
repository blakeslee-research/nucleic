import Foundation

@testable import NucleicCore

/// Owns a GitTestRepo's scratch directory for its whole value lifetime. Explicit `cleanup()` calls
/// remain useful at the test site; deinit also covers failures before a test can install a defer.
private final class GitTestRepoCleanup: @unchecked Sendable {
    private let container: String

    init(container: String) { self.container = container }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: container)
    }

    deinit { cleanup() }
}

/// A throwaway git repo under a temp dir, with deterministic identity, for the
/// WorktreeManager component tests (OBSERVABILITY: "real temp git repos"). Created
/// outside the iCloud tree (the system temporary directory) so it never trips the
/// provenance-xattr codesign issue and stays fast.
struct GitTestRepo {
    let root: String
    let git: GitRunner
    /// Parent of `root`; the default worktree base lands a sibling here.
    let container: String
    private let cleanupToken: GitTestRepoCleanup

    /// When `controlled` is true the repo is created under the Nucleic Control base
    /// (`~/.nucleic/control/`) so `Project.isNucleicControlled` is true — needed by tests that
    /// exercise Control-gated features (autoship, the managed sandbox). A unique UUID subdir
    /// keeps it isolated. Otherwise it lands under the system temp dir. The cleanup token removes
    /// it when this fixture leaves scope, including when setup or the test body throws.
    init(defaultBranch: String = "main", controlled: Bool = false) async throws {
        git = GitRunner()
        let parent = controlled
            ? ProjectCloner.controlBase
            : FileManager.default.temporaryDirectory.path
        container = (parent as NSString).appendingPathComponent("nucleic-tests-\(UUID().uuidString)")
        root = (container as NSString).appendingPathComponent("repo")
        cleanupToken = GitTestRepoCleanup(container: container)

        do {
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)

            try await git.checked(["init", "-b", defaultBranch], in: root)
            try await git.checked(["config", "user.name", "Nucleic Test"], in: root)
            try await git.checked(["config", "user.email", "test@nucleic.invalid"], in: root)
            try await git.checked(["config", "commit.gpgsign", "false"], in: root)
            // Seed an initial commit so there's a base to branch from.
            try write("README.md", "# test repo\n")
            try await git.checked(["add", "-A"], in: root)
            try await git.checked(["commit", "-m", "initial"], in: root)
        } catch {
            cleanupToken.cleanup()
            throw error
        }
    }

    func project(name: String = "test", defaultBranch: GitRef = "main") -> Project {
        Project(name: name, rootPath: root, defaultBranch: defaultBranch)
    }

    /// Writes a file (relative to a worktree path, or repo root by default).
    func write(_ relative: String, _ contents: String, in base: String? = nil) throws {
        let dir = base ?? root
        let path = (dir as NSString).appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try contents.write(toFile: path, atomically: true, encoding: .utf8)
    }

    func read(_ relative: String, in base: String? = nil) -> String? {
        let dir = base ?? root
        let path = (dir as NSString).appendingPathComponent(relative)
        return try? String(contentsOfFile: path, encoding: .utf8)
    }

    @discardableResult
    func run(_ args: [String], in cwd: String? = nil) async throws -> GitCommandResult {
        try await git.run(args, in: cwd ?? root)
    }

    func revParse(_ ref: String, in cwd: String? = nil) async throws -> String {
        try await git.checked(["rev-parse", ref], in: cwd ?? root)
    }

    /// Give the repo a real remote to push to: a bare repo beside it, wired up as `origin`
    /// (or `name`). A local path needs no credentials or network, so the push tests exercise the
    /// genuine `git push` / `ls-remote` code path rather than a stub. Returns the bare repo's path.
    @discardableResult
    func addBareRemote(name: String = "origin") async throws -> String {
        let path = (container as NSString).appendingPathComponent("\(name).git")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try await git.checked(["init", "--bare"], in: path)
        try await git.checked(["remote", "add", name, path], in: root)
        return path
    }

    /// Add a syntactically publishable network origin for routing-only tests. The reserved
    /// `.invalid` TLD guarantees that accidentally spending it can never reach a real forge.
    @discardableResult
    func addPublishablePlaceholderOrigin(
        name: String = "origin", repository: String
    ) async throws -> String {
        let url = "https://example.invalid/\(repository).git"
        try await git.checked(["remote", "add", name, url], in: root)
        return url
    }

    func cleanup() {
        cleanupToken.cleanup()
    }
}
