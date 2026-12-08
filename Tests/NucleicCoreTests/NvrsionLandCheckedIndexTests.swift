// Finding MF1 of the fourth H3 review (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, section 3.14; part H's
// `NvrsionTrunk.land`): a landing never commits with pathspecs. It used `add -A -- <specs>` (exit ignored) and then
// `commit --pathspec-from-file`, a partial commit that re-reads each listed file from the work tree without git's check
// for a link in the path, so `a/id` with `a` replaced by a link committed the file the link reaches. Now the commit records
// a second app-owned index, `<copy>.only` (HEAD plus a checked `add` of the specs), and the checked copy takes that index's
// entries for the specs through `reset`. These tests go through `land` and `landResidue`, so they reach part K0's wrapper,
// R1's builder, R6's descriptor files, A, B and C, and the app's runner (part D). Fix 2 (the fourth delta review's MA): the
// commit itself is `commit-tree` + `update-ref`, never a porcelain `commit`, which read the merge and cherry-pick state of
// the agent-writable admin directory; some tests plant that state through the runner's DEBUG spawn hook, right before
// the plumbing runs. Real git in throwaway repositories under
// a fresh temporary directory; the `.hostGitTestTrust` trait gives every test its own data root, and the trust snapshot
// is injected (the repositories are located without being recorded). The file uses links, so it is POSIX only.
#if !os(Windows)
import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore

@Suite("nvrsion land commits a second checked index, never pathspecs (MF1 of review 4)", .hostGitTestTrust)
struct NvrsionLandCheckedIndexTests {
    /// The review's case: HEAD has `a/id`; the directory `a` is replaced by a link to a directory outside the work tree
    /// that holds `id`. The landing fails (git's `add` refuses a path beyond a link), HEAD is unchanged, and no object
    /// with the outside file's content exists, let alone one reachable from HEAD. Also with the specs `a` and `a/id`,
    /// and through the residue sweep, which needs no user action. Protects `stageLanding`'s checked `add` on
    /// `<copy>.only` and the commit without pathspecs (the old path-limited commit stored the outside file).
    @Test func landRefusesAPathBeyondALink() async throws {
        let fixture = try LandFixture()
        defer { fixture.remove() }
        let trunk = NvrsionTrunk()
        let trunkPath = fixture.trunkPath
        try await fixture.ensureTrunk(trunk)
        try landWrite("a/id", "x\n", in: trunkPath)
        let first = await fixture.land(trunk, ["a/id"])
        guard case .landed = first else {
            Issue.record("expected the honest first landing, got \(first)")
            return
        }
        let head = try landGit(["rev-parse", "HEAD"], in: trunkPath)

        let hostDirectory = fixture.scratch + "/hostdir"
        try landWrite("id", "OUTSIDE-MARKER-MF1\n", in: hostDirectory)
        let blob = try landGit(["hash-object", hostDirectory + "/id"], in: trunkPath)
        try FileManager.default.removeItem(atPath: trunkPath + "/a")
        try FileManager.default.createSymbolicLink(atPath: trunkPath + "/a", withDestinationPath: hostDirectory)

        for paths in [["a/id"], ["a", "a/id"]] {
            let result = await fixture.land(trunk, paths)
            guard case .failed = result else {
                Issue.record("expected a refusal for \(paths), got \(result)")
                continue
            }
            #expect(try landGit(["rev-parse", "HEAD"], in: trunkPath) == head, "\(paths)")
            #expect(try landRun(["cat-file", "-e", blob], in: trunkPath).status != 0, "\(paths)")
        }

        // The residue sweep lists `a/id` (deleted, as git sees it through the link) and `a` (an untracked link). It
        // may commit `a` as a link; it never stores the outside file.
        _ = await fixture.withTrust {
            await trunk.landResidue(
                trunkPath: trunkPath, session: SessionID.generate(), excluding: [], message: "residue")
        }
        #expect(try landRun(["cat-file", "-e", blob], in: trunkPath).status != 0)
        #expect(try !landGit(["rev-list", "--objects", "HEAD"], in: trunkPath).contains(blob))
        #expect(try !landGitRaw(["log", "-p", "HEAD"], in: trunkPath).contains("OUTSIDE-MARKER-MF1"))
        #expect(!pathExists(try landAdminDirectory(ofWorktree: trunkPath) + "/index.lock"))
        #expect(fixture.copyFolderIsEmpty())
    }

    // MARK: Fix 2 (the fourth delta review: MA, SA, N2, test list items 1, 2, 7 and 8)

    /// The compare-and-swap: the agent moves the trunk's branch (by plumbing, since the wrapper holds the index lock)
    /// right before the landing's `update-ref`. The swap fails, the landing is staged again from the new HEAD, and it
    /// lands on top of the agent's commit, which stays in the history. Protects `update-ref HEAD <new> <head>` (a plain
    /// `update-ref HEAD <new>` drops the agent's commit) and the retry on a failed swap.
    @Test func landRetriesWhenHeadMovesUnderTheSwap() async throws {
        let fixture = try LandFixture()
        defer { fixture.remove() }
        let trunk = NvrsionTrunk()
        let trunkPath = fixture.trunkPath
        try await fixture.ensureTrunk(trunk)
        try landWrite("a.txt", "edit\n", in: trunkPath)
        let agent = LandOnce()
        let move: @Sendable (String) -> Void = { verb in
            guard verb == "update-ref", agent.claim() else { return }
            guard let made = try? landGit(
                ["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "the agent's own commit"], in: trunkPath)
            else { return }
            agent.record(made)
            _ = try? landGit(["update-ref", "HEAD", made], in: trunkPath)
        }
        let landed = await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(move) {
            await fixture.land(trunk, ["a.txt"])
        }
        let made = try #require(agent.value)
        guard case .landed(let sha) = landed else {
            Issue.record("expected a landing after the retry, got \(landed)")
            return
        }
        #expect(try landGit(["rev-list", "--parents", "-n", "1", sha], in: trunkPath) == "\(sha) \(made)")
        #expect(try landGit(["rev-parse", "HEAD"], in: trunkPath) == sha)
        #expect(try landGit(["show", "--name-only", "--format=", sha], in: trunkPath) == "a.txt")
        #expect(fixture.copyFolderIsEmpty())
    }

    /// Test 8 of the delta review: HEAD's tree itself is hostile. Its entry `a` is a tree holding `..`, holding `..`,
    /// holding `outside/id` (written with `hash-object -t tree --literally`), and the work tree has `a/new.txt`. The
    /// landing of `a` fails at `read-tree <head>` ("invalid path"), HEAD does not move, and the file that path would
    /// reach outside the work tree is stored nowhere. Protects the checked `read-tree` of the HEAD id in `stageLanding`.
    @Test func hostileHeadTreeFailsAtReadTree() async throws {
        let fixture = try LandFixture()
        defer { fixture.remove() }
        let trunk = NvrsionTrunk()
        let trunkPath = fixture.trunkPath
        try await fixture.ensureTrunk(trunk)
        // What `a/../../outside/id` reaches from the trunk.
        let outside = (trunkPath as NSString).deletingLastPathComponent + "/outside"
        try landWrite("id", "OUTSIDE-MARKER-TREE\n", in: outside)
        let marker = try landGit(["hash-object", outside + "/id"], in: trunkPath)

        let filler = try landGit(["hash-object", "-w", trunkPath + "/README.md"], in: trunkPath)
        func tree(_ entries: [(mode: String, name: String, id: String)]) throws -> String {
            var bytes: [UInt8] = []
            for entry in entries {
                bytes += Array("\(entry.mode) \(entry.name)".utf8) + [0] + landHexBytes(entry.id)
            }
            let file = fixture.scratch + "/tree-\(UUID().uuidString)"
            try Data(bytes).write(to: URL(fileURLWithPath: file))
            return try landGit(["hash-object", "-t", "tree", "--literally", "-w", file], in: trunkPath)
        }
        let leaf = try tree([("100644", "id", filler)])
        let named = try tree([("40000", "outside", leaf)])
        let up = try tree([("40000", "..", named)])
        let upAgain = try tree([("40000", "..", up)])
        let readme = try landGit(["rev-parse", "HEAD:README.md"], in: trunkPath)
        let root = try tree([("100644", "README.md", readme), ("40000", "a", upAgain)])
        let hostile = try landGit(["commit-tree", root, "-p", "HEAD", "-m", "hostile tree"], in: trunkPath)
        try landGit(["update-ref", "HEAD", hostile], in: trunkPath)

        try landWrite("a/new.txt", "new\n", in: trunkPath)
        let result = await fixture.land(trunk, ["a"])
        guard case .failed = result else {
            Issue.record("expected the landing to fail, got \(result)")
            return
        }
        #expect(try landGit(["rev-parse", "HEAD"], in: trunkPath) == hostile)
        #expect(try landRun(["cat-file", "-e", marker], in: trunkPath).status != 0)
        #expect(fixture.copyFolderIsEmpty())
    }

}

// MARK: - Helpers (private to this file)

/// A throwaway repository `<scratch>/repo` on `main` with one commit, nvrsion's trunk at `<repo>/.nucleic/trunk` (not
/// yet added), and a trust snapshot with no agent-writable root, so the repository is located without being recorded.
private struct LandFixture: Sendable {
    let scratch: String
    let repo: String
    let trunkBranch = "nucleic/trunk"
    let trust = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])

    init() throws {
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("h-mf1-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        scratch = landCanonicalPath(raw)
        repo = scratch + "/repo"
        try FileManager.default.createDirectory(atPath: repo + "/.nucleic", withIntermediateDirectories: true)
        try landGit(["init", "-q", "-b", "main"], in: repo)
        try landGit(["config", "user.name", "MF1 Test"], in: repo)
        try landGit(["config", "user.email", "test@nucleic.invalid"], in: repo)
        try landGit(["config", "commit.gpgsign", "false"], in: repo)
        try landWrite("README.md", "# mf1\n", in: repo)
        try landGit(["add", "-A"], in: repo)
        try landGit(["commit", "-q", "-m", "initial"], in: repo)
    }

    var trunkPath: String { repo + "/.nucleic/trunk" }

    func withTrust<T: Sendable>(_ body: () async throws -> T) async rethrows -> T {
        try await HostGitTrust.$override.withValue(trust) { try await body() }
    }

    func ensureTrunk(_ trunk: NvrsionTrunk) async throws {
        try await withTrust {
            try await trunk.ensureTrunk(root: repo, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
        }
    }

    func land(_ trunk: NvrsionTrunk, _ paths: [String]) async -> NvrLandResult {
        await withTrust {
            await trunk.land(trunkPath: trunkPath, session: SessionID.generate(), paths: paths, message: "edit")
        }
    }

    /// The wrapper's copy folder under the test's data root holds nothing: no copy, no `<copy>.only`, no lock.
    func copyFolderIsEmpty() -> Bool {
        let folder = NucleicPaths.dataRoot.appendingPathComponent("host-git/index", isDirectory: true).path
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).isEmpty
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: scratch)
    }
}

private struct LandGitFailure: Error, CustomStringConvertible {
    let description: String
}

private struct LandGitResult {
    let status: Int32
    let output: String
    let errors: String
}

/// `realpath` (the resolver's canonical form; Foundation's `resolvingSymlinksInPath` drops `/private` on macOS).
private func landCanonicalPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

private func pathExists(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0
}

private func landWrite(_ relative: String, _ contents: String, in directory: String) throws {
    let url = URL(fileURLWithPath: directory + "/" + relative)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(contents.utf8).write(to: url)
}

/// The admin directory a linked worktree's `.git` file names.
private func landAdminDirectory(ofWorktree workTree: String) throws -> String {
    let pointer = try String(contentsOfFile: workTree + "/.git", encoding: .utf8)
    guard let line = pointer.split(separator: "\n").first, line.hasPrefix("gitdir: ") else {
        throw LandGitFailure(description: "no gitdir pointer in the trunk's .git file")
    }
    let target = String(line.dropFirst("gitdir: ".count))
    return target.hasPrefix("/") ? target : landCanonicalPath(workTree + "/" + target)
}

/// A flag claimed once, from any task, and a value recorded by its claimer.
private final class LandOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var stored: String?

    /// True the first time only.
    func claim() -> Bool {
        lock.withLock {
            if done { return false }
            done = true
            return true
        }
    }

    func record(_ value: String) { lock.withLock { stored = value } }
    var value: String? { lock.withLock { stored } }
}

/// An object id printed by git, as its raw bytes.
private func landHexBytes(_ hex: String) -> [UInt8] {
    let digits = Array(hex.utf8)
    return stride(from: 0, to: digits.count - 1, by: 2).compactMap { index in
        UInt8(String(decoding: digits[index..<(index + 2)], as: UTF8.self), radix: 16)
    }
}

/// Real git, outside the app's runner: no user or system config, no prompt, no inherited `GIT_*` location; `env` on top.
private func landRun(
    _ arguments: [String], in directory: String, env: [String: String] = [:]
) throws -> LandGitResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git"] + arguments
    process.currentDirectoryURL = URL(fileURLWithPath: directory)
    var environment = ProcessInfo.processInfo.environment
    for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY"] {
        environment.removeValue(forKey: key)
    }
    environment["GIT_CONFIG_NOSYSTEM"] = "1"
    environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
    environment["GIT_TERMINAL_PROMPT"] = "0"
    for (key, value) in env { environment[key] = value }
    process.environment = environment
    let output = FileManager.default.temporaryDirectory.appendingPathComponent("h-mf1-git-\(UUID().uuidString)")
    let errors = FileManager.default.temporaryDirectory.appendingPathComponent("h-mf1-git-\(UUID().uuidString)")
    FileManager.default.createFile(atPath: output.path, contents: nil)
    FileManager.default.createFile(atPath: errors.path, contents: nil)
    defer {
        try? FileManager.default.removeItem(at: output)
        try? FileManager.default.removeItem(at: errors)
    }
    let outputHandle = try FileHandle(forWritingTo: output)
    let errorHandle = try FileHandle(forWritingTo: errors)
    process.standardOutput = outputHandle
    process.standardError = errorHandle
    process.standardInput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    try outputHandle.close()
    try errorHandle.close()
    return LandGitResult(
        status: process.terminationStatus,
        output: (try? String(contentsOf: output, encoding: .utf8)) ?? "",
        errors: (try? String(contentsOf: errors, encoding: .utf8)) ?? "")
}

/// `landRun`'s output exactly as git wrote it; throws on a non-zero exit.
private func landGitRaw(_ arguments: [String], in directory: String, env: [String: String] = [:]) throws -> String {
    let result = try landRun(arguments, in: directory, env: env)
    guard result.status == 0 else {
        throw LandGitFailure(description: "git \(arguments.joined(separator: " ")): \(result.errors)")
    }
    return result.output
}

/// `landGitRaw`, trimmed of surrounding whitespace and newlines.
@discardableResult
private func landGit(_ arguments: [String], in directory: String, env: [String: String] = [:]) throws -> String {
    try landGitRaw(arguments, in: directory, env: env).trimmingCharacters(in: .whitespacesAndNewlines)
}

// MARK: - Submodule paths (H3 call sites fix; finding F2 of part C's second fix round)

/// An `add` whose pathspec names a populated submodule, or a folder holding one, runs `git status` inside it with the
/// submodule's own config, so its filters run on the Mac; an `add` of ordinary files does not. The trunk here holds two
/// populated submodules, `sm` and `vend/sm2`, each with a clean filter in its own config that appends to a marker and a
/// stat-dirty `f.txt` (any `status` inside runs the filter; V with git 2.47.3: `add -A -- sm`, `-- vend`, `-- ./sm/`
/// all do).
@Suite("nvrsion land never runs git inside a submodule (H3 call sites fix)", .hostGitTestTrust)
struct NvrsionLandSubmoduleTests {
    /// Specs naming a submodule (`sm`, `./sm/`) or a folder holding one (`vend`) are not given to `add`: the filter never
    /// runs, the ordinary files among the specs land, and both submodule entries stay as HEAD has them. Protects the
    /// listing of `<copy>.only`'s submodule entries in `stageLanding` and the `leftOut` branch (without them the marker
    /// appears).
    @Test func landingLeavesSubmodulePathsOutOfAdd() async throws {
        let fixture = try LandFixture()
        defer { fixture.remove() }
        let trunk = NvrsionTrunk()
        try await fixture.ensureTrunk(trunk)
        let marker = try landSubmodules(["sm", "vend/sm2"], fixture: fixture)
        let trunkPath = fixture.trunkPath
        let gitlinks = try landGit(["ls-tree", "-r", "HEAD", "--", "sm", "vend/sm2"], in: trunkPath)
        try landWrite("a.txt", "a\n", in: trunkPath)
        try landWrite("vend/new.txt", "new\n", in: trunkPath)

        let result = await fixture.land(trunk, ["a.txt", "sm", "vend", "vend/new.txt", "./sm/"])
        guard case .landed(let sha) = result else {
            Issue.record("expected a landing, got \(result)")
            return
        }
        #expect(!pathExists(marker))
        let committed = try landGit(["show", "--name-only", "--format=", sha], in: trunkPath)
        #expect(Set(committed.split(separator: "\n").map(String.init)) == ["a.txt", "vend/new.txt"])
        #expect(try landGit(["ls-tree", "-r", sha, "--", "sm", "vend/sm2"], in: trunkPath) == gitlinks)
        #expect(fixture.copyFolderIsEmpty())
    }

}

/// Adds each of `paths` to the trunk as a populated submodule of one library repository (`f.txt` under
/// `f.txt filter=mk`), commits them with plain git, then defines `filter.mk.clean` in each submodule's own config as a
/// script appending to the returned marker path, and makes each `f.txt` stat-dirty.
private func landSubmodules(_ paths: [String], fixture: LandFixture) throws -> String {
    let library = fixture.scratch + "/lib"
    try landGit(["init", "-q", "-b", "main", library], in: fixture.scratch)
    try landWrite("f.txt", "hi\n", in: library)
    try landWrite(".gitattributes", "f.txt filter=mk\n", in: library)
    try landGit(["add", "-A"], in: library)
    try landGit(["-c", "user.name=T", "-c", "user.email=t@nucleic.invalid", "commit", "-q", "-m", "lib"], in: library)
    let trunkPath = fixture.trunkPath
    for path in paths {
        try landGit(["-c", "protocol.file.allow=always", "submodule", "add", "-q", library, path], in: trunkPath)
    }
    try landGit(["commit", "-q", "-m", "submodules"], in: trunkPath)
    let marker = fixture.scratch + "/marker"
    let script = fixture.scratch + "/clean.sh"
    try landWrite("clean.sh", "#!/bin/sh\necho ran >> '\(marker)'\ncat\n", in: fixture.scratch)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
    for path in paths {
        try landGit(["config", "filter.mk.clean", script], in: trunkPath + "/" + path)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: trunkPath + "/" + path + "/f.txt")
    }
    return marker
}

// MARK: - Recovery's whole-tree add (H3 round 6b; review 1, MF4 and its test 5)

/// `recover` commits the trunk's residue after a restart with a whole-tree `add` on the checked copy. A whole-tree `add`
/// runs `git status` inside every populated submodule the copy has an entry for (part C's second fix round, F2), so the
/// submodules' clean filters would run on the Mac; the entries of the submodule kind are now left out by literal
/// exclude pathspecs.
@Suite("nvrsion recovery's add never runs git inside a submodule (review 1, MF4)", .hostGitTestTrust)
struct NvrsionRecoverySubmoduleTests {
}
#endif
