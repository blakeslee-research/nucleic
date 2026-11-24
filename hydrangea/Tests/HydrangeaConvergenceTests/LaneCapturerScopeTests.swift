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

    /// `files` files spread over `directories` x `directories` directories.
    static func bigTree(_ root: String, files: Int, directories: Int = 40) throws -> [String] {
        var paths: [String] = []
        paths.reserveCapacity(files)
        let fm = FileManager.default
        for a in 0..<directories {
            for b in 0..<directories {
                let dir = "d\(a)/sub\(b)"
                try fm.createDirectory(
                    atPath: (root as NSString).appendingPathComponent(dir),
                    withIntermediateDirectories: true)
                for f in 0..<max(1, files / (directories * directories)) {
                    let relative = "\(dir)/file\(f).txt"
                    fm.createFile(
                        atPath: (root as NSString).appendingPathComponent(relative),
                        contents: Data("x".utf8))
                    paths.append(relative)
                }
            }
        }
        return paths
    }

    /// The old walk, whole: stat first, then the quadratic scope test.
    static func referenceWalk(_ root: String, scope: Set<String>?) -> Set<String> {
        let fm = FileManager.default
        var result = Set<String>()
        guard let enumerator = fm.enumerator(atPath: root) else { return result }
        while let next = enumerator.nextObject() as? String {
            if LaneCapturer.isGitInternal(next) {
                enumerator.skipDescendants()
                continue
            }
            let type = (try? fm.attributesOfItem(atPath: root + "/" + next))?[.type] as? FileAttributeType
            guard type == .typeRegular || type == .typeSymbolicLink else { continue }
            if let scope, !scope.contains(where: { next == $0 || next.hasPrefix($0 + "/") }) {
                continue
            }
            result.insert(next)
        }
        return result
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

    @Test("A walk with a scope lists what the old walk listed")
    func walkEquivalence() throws {
        let root = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        for path in [
            "a", "ab", "b/c/z", "b/cd", "b/c/dd", "b/c/d/e.txt", "dir/sub/f", "dir/sub/g/h", "dir/other",
            "x/y/z.txt", "x/y/w.txt", "x/q", "deep/1/2/3/4/5/leaf", "deep/1/2/3/4/sibling",
            ".git/config", "sub/.git/config", "sub/keep", ".hidden/file", "é/ü", "other/file",
        ] { try Self.touch(root, path) }
        try FileManager.default.createSymbolicLink(
            atPath: (root as NSString).appendingPathComponent("link"), withDestinationPath: "a")
        try FileManager.default.createSymbolicLink(
            atPath: (root as NSString).appendingPathComponent("b/dirlink"), withDestinationPath: "../dir")

        let scopes: [Set<String>?] = [
            nil, [], ["a"], ["a", "ab"], ["b"], ["b/c"], ["b/c/d/e.txt", "dir/sub"],
            ["dir/sub/", "x/y/z.txt"], ["deep/1/2/3/4/5/leaf"], ["deep"], ["deep/1/2"],
            ["link", "b/dirlink"], [".git", "sub/.git/config", "sub"], [".hidden"], ["é"],
            ["missing/path", "other/file"], ["x/y", "x/q", "nothing"], [""],
        ]
        for scope in scopes {
            #expect(
                LaneCapturer.walk(root, scope: scope) == Self.referenceWalk(root, scope: scope),
                "walk differs for scope \(String(describing: scope))")
        }
    }

    @Test("A path is tested against the scope before it is stat'ed, and out-of-scope subtrees are not entered")
    func scopeBeforeStat() throws {
        let root = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        for path in [
            "in/a", "in/deep/b", "toward/target/c", "toward/other/d", "toward/side",
            "out/e", "out/sub/f", "out2/g",
        ] { try Self.touch(root, path) }

        final class Stats: @unchecked Sendable {
            let lock = NSLock()
            var paths: [String] = []
            func note(_ path: String) { lock.withLock { paths.append(path) } }
        }
        let stats = Stats()
        let listed = LaneCapturer.walk(
            root, scope: ["in", "toward/target/c"],
            fileType: { path in
                stats.note(path)
                return (try? FileManager.default.attributesOfItem(atPath: path))?[.type]
                    as? FileAttributeType
            })
        #expect(listed == ["in/a", "in/deep/b", "toward/target/c"])
        let prefix = root + "/"
        let statted = Set(stats.paths.map { String($0.dropFirst(prefix.count)) })
        #expect(statted == ["in", "in/a", "in/deep", "in/deep/b", "toward/target/c"])
    }

    @Test("An out-of-scope file does not end the enumeration of its in-scope siblings")
    func outOfScopeFileKeepsSiblings() throws {
        let root = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        // Many out-of-scope files and a linked-worktree `.git` file, whichever order the
        // enumerator lists them in; on Darwin `skipDescendants()` on a file ends the directory.
        var wanted = Set<String>()
        for index in 0..<30 {
            try Self.touch(root, "dir/aa-out\(index)")
            try Self.touch(root, "dir/zz-out\(index)")
            try Self.touch(root, "dir/in/file\(index)")
            wanted.insert("dir/in/file\(index)")
        }
        try Self.touch(root, ".git", "gitdir: /elsewhere")
        try Self.touch(root, "zz-last")
        wanted.insert("zz-last")
        #expect(LaneCapturer.walk(root, scope: wanted) == wanted)
        #expect(LaneCapturer.walk(root, scope: nil) == wanted.union((0..<30).flatMap {
            ["dir/aa-out\($0)", "dir/zz-out\($0)"]
        }))
    }

    // MARK: - Cost

    @Test("Matching 20,000 paths against 5,000 scope paths stays linear")
    func matcherCost() {
        var scope = Set<String>()
        var paths: [String] = []
        for a in 0..<40 {
            for b in 0..<40 {
                for f in 0..<13 { paths.append("d\(a)/sub\(b)/file\(f).txt") }
            }
        }
        for (index, path) in paths.enumerated() where index % 4 == 0 { scope.insert(path) }
        #expect(paths.count >= 20_000)
        #expect(scope.count >= 5_000)

        let clock = ContinuousClock()
        var hits = 0
        let elapsed = clock.measure {
            let matcher = LaneScopeMatcher(scope)
            for path in paths where matcher.contains(path) { hits += 1 }
        }
        #expect(hits == scope.count)
        var oldHits = 0
        let oldSample = clock.measure {
            for path in paths.prefix(1_000) where Self.reference(path, scope) { oldHits += 1 }
        }
        print("LANESCOPE matcher: new \(elapsed) for \(paths.count) paths; old predicate \(oldSample) for 1,000 of them")
        // The quadratic predicate does ~10^8 string compares here (tens of seconds on Linux).
        #expect(elapsed < .seconds(2), "took \(elapsed)")
    }

    @Test("A walk of a 20,000-file tree with a 5,000-path scope finishes in bounded time")
    func walkCost() throws {
        let root = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let files = try Self.bigTree(root, files: 20_800)
        #expect(files.count >= 20_000)
        let scope = Set(files.enumerated().filter { $0.offset % 4 == 0 }.map(\.element))
        #expect(scope.count >= 5_000)

        let clock = ContinuousClock()
        var listed = Set<String>()
        let elapsed = clock.measure { listed = LaneCapturer.walk(root, scope: scope) }
        #expect(listed == scope)
        print("LANESCOPE walk: new \(elapsed)")
        // The old walk took ~11 s here on Linux (more on Darwin's bridged paths).
        #expect(elapsed < .seconds(3), "took \(elapsed)")
    }

    // MARK: - Pathspec chunking

    @Test("Pathspec chunks keep every path in order and stay under the byte budget")
    func chunking() {
        let paths = (0..<5_000).map { "some/directory/with/a/long/name/file-\($0).swift" }
        let chunks = LaneCapturer.pathspecChunks(paths)
        #expect(chunks.flatMap { $0 } == paths)
        #expect(chunks.count > 1)
        for chunk in chunks {
            let bytes = chunk.reduce(0) { $0 + $1.utf8.count + ":(literal)".utf8.count + 1 }
            #expect(bytes <= LaneCapturer.pathspecChunkBytes)
        }
        #expect(LaneCapturer.pathspecChunks([]).isEmpty)
        // One path over the budget still travels, alone.
        let huge = String(repeating: "h", count: LaneCapturer.pathspecChunkBytes + 1)
        #expect(LaneCapturer.pathspecChunks(["a", huge, "b"]) == [["a"], [huge], ["b"]])
    }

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

    @Test("A scope of 5,000 pathspecs is listed by git in chunks, never by the walk")
    func largeScopeThroughGit() async throws {
        let (repo, files) = try await Self.repo(files: 5_000)
        defer { repo.cleanup() }
        try await repo.git.checked(["add", "-A"], in: repo.root)
        try repo.write("src/untracked-new.txt", "u")
        // `ignored.log` is in the scope: git excludes it, the walk would list it.
        let scope = Set(files + ["ignored.log", "src/untracked-new.txt", "no/such/path"])
        #expect(LaneCapturer.pathspecChunks(scope.sorted()).count > 1)
        let listing = await LaneCapturer.list(root: repo.root, scope: scope)
        #expect(listing.paths == Set(files + ["src/untracked-new.txt"]))
        #expect(listing.scope == scope)
        #expect(listing.base != nil)
    }

    @Test("A scope too large for the pathspec cap is filtered from one unscoped listing")
    func oversizedScopeFiltersUnscoped() async throws {
        let (repo, files) = try await Self.repo(files: 300)
        defer { repo.cleanup() }
        // Several MiB of pathspecs (most name nothing): far over `maxPathspecChunks` chunks.
        var scope = Set(files.filter { $0.hasSuffix("7.txt") })
        scope.insert("ignored.log")
        scope.insert("README.md")
        for index in 0..<40_000 { scope.insert("absent/\(String(repeating: "q", count: 100))-\(index)") }
        #expect(
            LaneCapturer.pathspecChunks(scope.sorted()).count > LaneCapturer.maxPathspecChunks)
        let listing = await LaneCapturer.list(root: repo.root, scope: scope)
        #expect(listing.paths == Set(files.filter { $0.hasSuffix("7.txt") } + ["README.md"]))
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

    @Test("When git cannot list at all, the scoped walk answers")
    func totalFailureWalks() async throws {
        let root = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        for path in ["a/1", "a/2", "b/3", "c"] { try Self.touch(root, path) }
        let git = try Self.fakeGit(in: root, failing: "echo 'fatal: not a git repository' >&2; exit 128")
        let listing = await LaneCapturer.list(root: root, scope: ["a", "c"], git: git)
        #expect(listing.paths == ["a/1", "a/2", "c"])
        #expect(listing.base == nil)
        #expect(listing.completeness == .notRepository)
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

    @Test("A scoped listing git warns on falls back to the unscoped one, and a warning there degrades it")
    func scopedWarningDegrades() async throws {
        let (repo, files) = try await Self.repo(files: 30)
        defer { repo.cleanup() }
        let scope: Set<String> = ["src/d2", "ignored.log"]
        // Only the scoped listing warns: the unscoped one answers, filtered by the scope.
        let scopedOnly = try Self.fakeGit(
            in: repo.container,
            failing: #"for a in "$@"; do [ "$a" = "--" ] && { git "$@"; echo "warning: unable to access 'src/d2/.gitignore': Permission denied" >&2; exit 0; }; done"#)
        let fallback = await LaneCapturer.list(root: repo.root, scope: scope, git: scopedOnly)
        #expect(fallback.completeness == .complete)
        #expect(fallback.paths == Set(files.filter { $0.hasPrefix("src/d2/") }))
        // Both warn: degraded, with the warning as the reason.
        let always = try Self.fakeGit(
            in: repo.container,
            failing: #"[ "$1" = "ls-files" ] && { git "$@"; echo "warning: could not open directory 'src/': Permission denied" >&2; exit 0; }"#)
        let degraded = await LaneCapturer.list(root: repo.root, scope: scope, git: always)
        #expect(degraded.degradedReason?.contains("could not open directory") == true)
        #expect(degraded.paths.isEmpty)
        let whole = await LaneCapturer.list(root: repo.root, git: always)
        #expect(whole.degradedReason != nil)
        #expect(whole.paths.isEmpty)
    }

    @Test("A walk with a scope reports an ancestor it cannot open, and leaves out-of-scope ones alone")
    func scopedWalkErrors() throws {
        let root = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        for path in ["in/a", "out/locked/b", "toward/target/c"] { try Self.touch(root, path) }
        var probed: [String] = []
        let result = LaneCapturer.walkListing(
            root, scope: ["in", "toward/target/c"],
            openDirectory: { path in
                probed.append(path)
                return path.hasSuffix("/locked") ? EACCES : LaneCapturer.openDirectory(path)
            })
        #expect((try? result.get()) == ["in/a", "toward/target/c"])
        let prefix = root + "/"
        // The root, the scope directory, and the ancestors on the way to a scope path.
        #expect(Set(probed.map { $0 == root ? "" : String($0.dropFirst(prefix.count)) })
            == ["", "in", "toward", "toward/target"])
    }

    // MARK: - Capture bound

    actor Probe {
        private(set) var running = 0
        private(set) var widest = 0
        private(set) var finished = 0
        func enter() { running += 1; widest = max(widest, running) }
        func leave() { running -= 1; finished += 1 }
    }

    @Test("The capture gate admits at most its limit at once and runs every capture")
    func gateBound() async {
        let gate = LaneCaptureGate(limit: 2)
        let probe = Probe()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    await gate.run {
                        await probe.enter()
                        try? await Task.sleep(nanoseconds: 20_000_000)
                        await probe.leave()
                    }
                }
            }
        }
        #expect(await probe.finished == 12)
        #expect(await probe.widest == 2)
        #expect(await gate.peak == 2)
    }

    @Test("A gate of one serializes, and returns each body's value")
    func gateSerializes() async {
        let gate = LaneCaptureGate(limit: 1)
        let probe = Probe()
        let values = await withTaskGroup(of: Int.self) { group in
            for index in 0..<6 {
                group.addTask {
                    await gate.run {
                        await probe.enter()
                        await Task.yield()
                        await probe.leave()
                        return index
                    }
                }
            }
            var all: [Int] = []
            for await value in group { all.append(value) }
            return all.sorted()
        }
        #expect(values == Array(0..<6))
        #expect(await probe.widest == 1)
    }

    /// h3-sdk-fix-4-p1 (review 10, S3-3): a scope entry's ancestors are cut at 0x2F bytes. A scope `a\u{600}` (a folder
    /// whose name ends with a Prepend code point) contains `a\u{600}/x`, and a scope `d/\u{301}e/f` has `d` and
    /// `d/\u{301}e` as ancestors, as the kernel and the full listing cut them. Protects the byte walk of
    /// `LaneScopeMatcher.forEachPrefix`. Fails before this round: the `Character` walk never stopped at a merged slash.
    @Test func aScopeCutsAtBytes() {
        let matcher = LaneScopeMatcher(["a\u{600}", "d/\u{301}e/f"])
        #expect(matcher.contains("a\u{600}/x"))
        #expect(matcher.contains("d/\u{301}e/f/g"))
        #expect(matcher.isAncestor("d"))
        #expect(matcher.isAncestor("d/\u{301}e"))
        #expect(!matcher.contains("a\u{600}x"))
        #expect(!matcher.contains("d/\u{301}e"))
    }

    /// h3-sdk-fix-4-p1 (review 10 S2-10; lane review 2 S2-A): git's `-z` output is cut at NUL BYTES (a name that
    /// starts with a combining mark is not merged into the NUL before it), and two names that are the same characters
    /// in other bytes (two files on ext4) both stay out, visibly, rather than one of them travelling at random.
    /// Protects `LaneCapturer.listedNames` and `byteDistinct`. Fails before this round: `split(separator: "\0")`
    /// merged `\u{301}b` with the NUL before it and both names left the listing.
    @Test func aZListingIsCutAtNulBytesAndKeepsNoMergedSpelling() throws {
        let root = try Self.tempDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let output = "a\u{0}\u{301}b\u{0}caf\u{E9}\u{0}cafe\u{301}\u{0}ok\u{0}"
        let names = LaneCapturer.listedNames(output, root: root)
        #expect(names.contains("a"))
        #expect(names.contains { $0.utf8.elementsEqual("\u{301}b".utf8) })
        #expect(names.contains("ok"))
        #expect(!names.contains { $0.hasPrefix("caf") })
        #expect(names.count == 3)
        // A repaired name (U+FFFD) that names nothing on disk is left out; one that is a real file's name travels.
        try Self.touch(root, "real\u{FFFD}")
        let repaired = LaneCapturer.listedNames("gone\u{FFFD}\u{0}real\u{FFFD}\u{0}", root: root)
        #expect(repaired == ["real\u{FFFD}"])
    }
}
