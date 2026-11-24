import Foundation
import HydrangeaCore

/// A throwaway git repo under the temp dir with a deterministic identity, for the follower's
/// real-git tests. `container` is its parent, so a test can put worktrees and peers beside it.
struct GitTestRepo {
    let root: String
    let git: GitRunner
    let container: String

    init(defaultBranch: String = "main") async throws {
        git = GitRunner()
        container = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("hydrangea-convergence-\(UUID().uuidString)")
        root = (container as NSString).appendingPathComponent("repo")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try await git.checked(["init", "-q", "-b", defaultBranch], in: root)
        try await git.checked(["config", "user.name", "Hydrangea Test"], in: root)
        try await git.checked(["config", "user.email", "test@hydrangea.invalid"], in: root)
        try await git.checked(["config", "commit.gpgsign", "false"], in: root)
        try write("README.md", "# test repo\n")
        try await git.checked(["add", "-A"], in: root)
        try await git.checked(["commit", "--allow-empty", "-q", "-m", "initial"], in: root)
    }

    func write(_ relative: String, _ contents: String, in base: String? = nil) throws {
        let path = ((base ?? root) as NSString).appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try contents.write(toFile: path, atomically: true, encoding: .utf8)
    }

    func read(_ relative: String, in base: String? = nil) -> String? {
        let path = ((base ?? root) as NSString).appendingPathComponent(relative)
        return try? String(contentsOfFile: path, encoding: .utf8)
    }

    @discardableResult
    func run(_ args: [String], in cwd: String? = nil) async throws -> GitCommandResult {
        try await git.run(args, in: cwd ?? root)
    }

    func revParse(_ ref: String, in cwd: String? = nil) async throws -> String {
        try await git.checked(["rev-parse", ref], in: cwd ?? root)
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: container)
    }
}
