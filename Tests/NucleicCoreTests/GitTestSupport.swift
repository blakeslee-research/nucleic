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
        // The process guards point `ProjectCloner.controlBase` at a temporary folder; make sure they ran
        // before the base is read (a suite without a trait that calls `install()` would get the real one).
        // Integration round 5a (assigned item a): for every fixture, so the process default of the developer-free git
        // settings is in place before the app's runner first lists the user's configuration.
        TestProcessGuards.install()
        let parent = controlled
            ? ProjectCloner.controlBase
            : FileManager.default.temporaryDirectory.path
        let newContainer = (parent as NSString).appendingPathComponent("nucleic-tests-\(UUID().uuidString)")
        // Refuse, before anything is created (and before the cleanup token that would remove it exists), a
        // controlled fixture that would land in the user's real `~/.nucleic`.
        if controlled { try Self.requireRedirectedControlBase(parent: parent, container: newContainer) }
        container = newContainer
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

    /// Thrown instead of creating (or later removing) a controlled fixture where the user's real projects live.
    struct ControlledFixtureRefused: Error, CustomStringConvertible {
        let description: String
    }

    /// The guard of `controlled: true`: the directory about to be created (and removed again) must lie below the
    /// redirected control base, and neither it nor that base may lie at or below the user's real `.nucleic` folder
    /// (the home folder from `HOME`, from the password database, and from `NSHomeDirectory()`, each as given and
    /// fully resolved). A test that would write to the real place fails here instead.
    static func requireRedirectedControlBase(parent: String, container: String) throws {
        #if DEBUG
        guard ProjectCloner.ControlBaseCache.testRedirectedBase != nil else {
            throw ControlledFixtureRefused(
                description: "GitTestRepo(controlled: true) without a redirected control base (TestProcessGuards.install() did not run): \(container)")
        }
        // `realpath` of the deepest existing ancestor plus the missing tail: the container is not created yet.
        func resolved(_ path: String) -> String {
            let standard = (path as NSString).standardizingPath
            if let real = realpath(standard, nil) {
                defer { free(real) }
                return String(cString: real)
            }
            guard standard != "/", !standard.isEmpty else { return standard }
            let head = resolved((standard as NSString).deletingLastPathComponent)
            return (head as NSString).appendingPathComponent((standard as NSString).lastPathComponent)
        }
        func isBelow(_ path: String, _ ancestor: String) -> Bool {
            let child = resolved(path), top = resolved(ancestor)
            return child == top || child.hasPrefix(top.hasSuffix("/") ? top : top + "/")
        }
        guard (container as NSString).deletingLastPathComponent == parent,
              isBelow(container, ProjectCloner.controlBase)
        else {
            throw ControlledFixtureRefused(
                description: "GitTestRepo(controlled: true): \(container) is not below the redirected control base \(ProjectCloner.controlBase)")
        }
        var homes = [NSHomeDirectory(), FileManager.default.homeDirectoryForCurrentUser.path]
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir { homes.append(String(cString: dir)) }
        for home in homes {
            let realNucleic = (home as NSString).appendingPathComponent(".nucleic")
            if isBelow(container, realNucleic) || isBelow(parent, realNucleic) {
                throw ControlledFixtureRefused(
                    description: "GitTestRepo(controlled: true): \(container) is below the real \(realNucleic); a test must never write there")
            }
        }
        #endif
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
    ///
    /// The bare repository is made with plain git, not through the app's runner: it stands for a remote that exists outside
    /// the app, and the runner refuses `init --bare` inside an agent-writable root (a controlled repo's container is one).
    @discardableResult
    func addBareRemote(name: String = "origin") async throws -> String {
        let path = (container as NSString).appendingPathComponent("\(name).git")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        #if os(Windows)
        try await git.checked(["init", "--bare"], in: path)
        #else
        try Self.plainGit(["init", "-q", "--bare"], in: path)
        #endif
        try await git.checked(["remote", "add", name, path], in: root)
        return path
    }

    /// `git <args>` in `cwd` (the repository by default) with plain git, never through the app's runner: a set-up step
    /// that stands for the user's or the agent's own git, such as a merge the app does not make (the runner now runs a
    /// non-fast-forward merge only on its checked copy of the index). The identity is given, so the commit it may write
    /// does not depend on the machine's config. Returns git's exit status.
    @discardableResult
    func plain(_ args: [String], in cwd: String? = nil) async throws -> Int32 {
        let identity = ["-c", "user.name=Nucleic Test", "-c", "user.email=test@nucleic.invalid", "-c", "commit.gpgsign=false"]
        #if os(Windows)
        return try await git.run(identity + args, in: cwd ?? root).status
        #else
        do {
            try Self.plainGit(identity + args, in: cwd ?? root)
            return 0
        } catch GitError.commandFailed(_, let status, _) {
            return status
        }
        #endif
    }

    #if !os(Windows)
    /// `git <args>` in `cwd`, run directly (never through `GitRunner`), with the test process's own environment minus the
    /// variables that name a repository. Bounded: killed after 60 seconds. Throws on a non-zero exit.
    private static func plainGit(_ args: [String], in cwd: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        var environment = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE"] { environment[key] = nil }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        let command = "git " + args.joined(separator: " ")
        try process.run()
        if exited.wait(timeout: .now() + 60) == .timedOut {
            process.terminate()
            _ = exited.wait(timeout: .now() + 5)
            throw GitError.timedOut(command: command, seconds: 60)
        }
        guard process.terminationStatus == 0 else {
            throw GitError.commandFailed(command: command, status: process.terminationStatus, stderr: "")
        }
    }
    #endif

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
