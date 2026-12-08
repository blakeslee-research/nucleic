import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaConvergence

/// How `LaneCapturer` narrows a listing to a watcher scope. Canary 1020 spun 16 worker threads for
/// up to 45 minutes in `walk`, whose scope test compared every enumerated file with every scope
/// path on bridged strings; these pin the same answers at a cost that does not grow with the
/// product, and git given a scope it can take.
@Suite("Lane capturer scope", .serialized)
struct LaneCapturerScopeTests {
    /// The predicate `walk` and `capture` used before the scope became a set.
    static func reference(_ path: String, _ scope: Set<String>) -> Bool {
        scope.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// A temp dir to build trees in; the caller removes it.
    static func tempDirectory() throws -> String {
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("hydrangea-lane-scope-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    static func touch(_ root: String, _ relative: String, _ text: String = "x") throws {
        let path = (root as NSString).appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: false, encoding: .utf8)
    }

    // MARK: - Matching

    @Test("The scope matcher answers as the old predicate did, edge cases included")
    func matcherEquivalence() {
        let scope: Set<String> = [
            "a", "b/c", "dir/sub/", "ab", "x/y/z.txt", "", "é/ü", "e\u{301}/dir", "sp ace/file",
        ]
        let paths = [
            "a", "a/b", "a/b/c", "ab", "ab/c", "abc", "b", "b/c", "b/c/d", "b/cd", "b/c.txt",
            "dir/sub", "dir/sub/", "dir/sub/file", "dir/sub//file", "dir", "x/y/z.txt",
            "x/y/z.txt/more", "x/y", "x/y/z.txtx", "é", "é/ü", "é/ü/file", "e\u{301}/ü",
            "é/dir", "e\u{301}/dir/f", "/a", "/", "", "sp ace/file", "sp ace", "a\u{301}/b",
        ]
        let matcher = LaneScopeMatcher(scope)
        for path in paths {
            #expect(
                matcher.contains(path) == Self.reference(path, scope),
                "disagreed on \(path.debugDescription)")
        }
        #expect(LaneScopeMatcher([]).contains("a") == false)
    }

    // MARK: - Cost

    // MARK: - Pathspec chunking

    // MARK: - list() through git

    /// A repo with `count` tracked files under `src/`, plus an ignored file the walk would list.
    static func repo(files count: Int, nameLength: Int = 0) async throws -> (GitTestRepo, [String]) {
        let repo = try await GitTestRepo()
        try repo.write(".gitignore", "ignored.log\n")
        try repo.write("ignored.log", "noise")
        let padding = String(repeating: "p", count: nameLength)
        var paths: [String] = []
        for index in 0..<count {
            let relative = "src/d\(index % 50)/\(padding)file\(index).txt"
            try repo.write(relative, "n\(index)")
            paths.append(relative)
        }
        return (repo, paths)
    }

    /// A `git` that fails when given a pathspec (`--`) and otherwise is git, then one that always
    /// fails.
    static func fakeGit(in directory: String, failing: String) throws -> GitRunner {
        let script = (directory as NSString).appendingPathComponent("fake-git-\(UUID().uuidString)")
        let body = """
            #!/bin/sh
            \(failing)
            exec git "$@"
            """
        try body.write(toFile: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        return GitRunner(executable: script)
    }

    @Test("When git fails on the scoped listing, an unscoped listing is filtered by the same scope")
    func scopedFailureFallsBackToUnscoped() async throws {
        let (repo, files) = try await Self.repo(files: 60)
        defer { repo.cleanup() }
        try repo.write("src/d3/new-untracked.txt", "u")
        let git = try Self.fakeGit(
            in: repo.container,
            failing: #"for a in "$@"; do [ "$a" = "--" ] && { echo "Argument list too long" >&2; exit 126; }; done"#)
        let scope: Set<String> = [
            "src/d1", "src/d2/file2.txt", "src/d3/new-untracked.txt", "ignored.log", "README.md",
            "src/d9/file9.txt/not-a-dir", "missing",
        ]
        let listing = await LaneCapturer.list(root: repo.root, scope: scope, git: git)
        var expected = Set(files.filter { $0.hasPrefix("src/d1/") })
        expected.formUnion(["src/d2/file2.txt", "src/d3/new-untracked.txt", "README.md"])
        #expect(listing.paths == expected)
        #expect(listing.paths.contains("ignored.log") == false)
        // The filter is the scope's, not a whole-tree listing.
        #expect(listing.paths.contains("src/d4/file4.txt") == false)
    }

    @Test("Inside a repository a listing git cannot give is degraded, never walked")
    func repositoryFailureNeverWalks() async throws {
        let (repo, files) = try await Self.repo(files: 40)
        defer { repo.cleanup() }
        // Every ls-files fails, scoped or not; rev-parse is git, so the root is a repository.
        let git = try Self.fakeGit(
            in: repo.container,
            failing: #"[ "$1" = "ls-files" ] && { echo "fatal: index file corrupt" >&2; exit 128; }"#)
        for scope: Set<String>? in [nil, ["src/d1", "ignored.log"]] {
            let listing = await LaneCapturer.list(root: repo.root, scope: scope, git: git)
            #expect(listing.degradedReason?.contains("index file corrupt") == true)
            #expect(listing.paths.isEmpty)
            #expect(listing.scope == scope)
        }
        // The same tree through git proper lists, and leaves the ignored file out.
        let listing = await LaneCapturer.list(root: repo.root, scope: ["src/d1", "ignored.log"])
        #expect(listing.completeness == .complete)
        #expect(listing.paths == Set(files.filter { $0.hasPrefix("src/d1/") }))
    }

    // MARK: - Capture bound

    actor Probe {
        private(set) var running = 0
        private(set) var widest = 0
        private(set) var finished = 0
        func enter() { running += 1; widest = max(widest, running) }
        func leave() { running -= 1; finished += 1 }
    }

}
