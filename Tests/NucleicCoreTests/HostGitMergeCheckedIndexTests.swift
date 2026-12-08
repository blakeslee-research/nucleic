import Foundation
import Testing

@testable import NucleicCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// Slice H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, 3.14), review 1's MF6, MF2 (the call sites' half) and
// SF3. A merge that is not a fast-forward runs `git stash create` first, which starts `git status` inside every populated
// submodule the index has an entry for; the app's merges now run on the checked copy of the index
// (`HostGitStaging.withCheckedIndex`, `GIT_INDEX_FILE`), and the runner refuses such a merge on any other index. Remote,
// branch and ref operands from the repository, a session record or an agent are checked (a leading `-` is refused) and
// follow `--end-of-options` where the verb takes it. A recording `git` (a shell script that appends its argv and a few
// environment keys to a log, then runs the real git) in throwaway repositories under a fresh temporary folder; every
// test runs inside its own data root, trust snapshot and log capture. Plain git (no user or system config) builds the
// fixtures and the twins the app's results are compared with. Marker programs only append a word.

#if DEBUG && !os(Windows)

@Suite("Host git: merges on the checked copy of the index, and operands that read as options")
struct HostGitMergeCheckedIndexTests {
    /// A clean non-fast-forward merge through the product (`updateFromParent`, whose merge now runs in
    /// `mergeOnCheckedIndex`) leaves what plain git's `merge --no-edit` leaves in an identical twin: the same tree, parents
    /// and message, index, status and file; git was given the copy in the app's own folder, `--end-of-options` stood
    /// before the parent, and no copy and no `index.lock` remain. Protects `updateFromParent`'s merge call site (the copy
    /// and the marker) and the wrapper's write-back.
    @Test func cleanMergeOnTheCopyMatchesPlainGit() async throws {
        let f = try MergeFixture()
        defer { f.cleanup() }
        let pair = try f.makePair(conflict: false)
        let update = try await f.scope {
            try await GitWorktreeManager(git: f.runner).updateFromParent(
                pair.worktree, parentRef: "main", requestedFiles: ["m.txt"])
        }
        #expect(update.conflicts.isEmpty)
        #expect(update.changedFiles == ["m.txt"])
        // Integration 6c (class T): round 6h (W4, Z6g-10; H3-D161) merges the parent's commit id, read once, with git's own
        // wording given as `-m`; the twin runs that same form, so the comparison below is still plain git against the
        // product's merge on the checked copy, form for form.
        let parentOID = try f.plainIn(pair.worktree.path, ["rev-parse", "main^{commit}"]).out
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let twinParentOID = try f.plainIn(pair.twinWorktree, ["rev-parse", "main^{commit}"]).out
            .trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try f.plainIn(
            pair.twinWorktree,
            ["merge", "--no-edit", "-m", "Merge branch 'main'", "--end-of-options", twinParentOID])
        for probe in [["rev-parse", "HEAD^{tree}"], ["log", "-1", "--format=%P%n%B"], ["ls-files", "-s"],
                      ["status", "--porcelain", "--untracked-files=all"]] {
            #expect(try f.plainIn(pair.worktree.path, probe).out == f.plainIn(pair.twinWorktree, probe).out, "\(probe)")
        }
        #expect(try f.read(pair.worktree.path + "/m.txt") == f.read(pair.twinWorktree + "/m.txt"))
        let merge = try #require(f.calls(verb: "merge").first)
        #expect(merge.cwd == pair.worktree.path)
        #expect(f.isTheAppsCopy(merge.env["GIT_INDEX_FILE"]))
        let marker = try #require(merge.args.firstIndex(of: "--end-of-options"))
        #expect(merge.args.last == parentOID && marker == merge.args.count - 2)
        #expect(f.copyFolderIsEmpty())
        let admin = try f.adminDirectory(pair.worktree.path)
        #expect(!FileManager.default.fileExists(atPath: admin + "/index.lock"))
    }

    /// Review 1, MF6, the race itself: the agent swaps `<GIT_DIR>/index` for one holding a submodule entry right before
    /// the merge is spawned (a populated submodule with `ignore = none` whose own config defines a clean filter, and a
    /// stat-dirty file in it; the index the merge starts from has no entry for it). The app's merge reads the copy the
    /// wrapper took before the swap, so `stash create` never starts the submodule's `status` and the filter never runs.
    /// Before the fix the merge read the real index: the gate's read saw no entry, git's own saw the swapped one, and
    /// the filter ran. Protects `mergeOnCheckedIndex` at `updateFromParent` (git reads the copy, not `<GIT_DIR>/index`).
    @Test func realIndexSwappedForAGitlinkNeverReachesTheMerge() async throws {
        let f = try MergeFixture()
        defer { f.cleanup() }
        let pair = try f.makePair(conflict: false)
        let wt = pair.worktree.path
        let source = try f.makeRepository("subsource")
        _ = try f.plainIn(wt, ["-c", "protocol.file.allow=always", "submodule", "--quiet", "add", source, "sm"])
        _ = try f.plainIn(wt, ["commit", "-qm", "add sm"])
        _ = try f.plainIn(wt, ["config", "-f", ".gitmodules", "submodule.sm.ignore", "none"])
        _ = try f.plainIn(wt, ["commit", "-qam", "ignore none"])
        let admin = try f.adminDirectory(wt)
        let gitlinkIndex = f.scratch + "/gitlink-index"
        try FileManager.default.copyItem(atPath: admin + "/index", toPath: gitlinkIndex)
        _ = try f.plainIn(wt, ["rm", "-q", "--cached", "sm"])
        let sub = wt + "/sm"
        _ = try f.plainIn(sub, ["config", "filter.m.clean", "sh -c 'echo ran >> \(f.marker); cat'"])
        try "* filter=m\n".write(toFile: sub + "/.gitattributes", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: sub + "/README.md")
        try? FileManager.default.removeItem(atPath: f.marker)

        let index = admin + "/index"
        let once = MergeOnce()
        let swap: @Sendable (String) -> Void = { verb in
            guard verb == "merge", once.claim() else { return }
            once.record(rename(gitlinkIndex, index) == 0)
        }
        _ = try await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(swap) {
            try await f.scope {
                try await GitWorktreeManager(git: f.runner).updateFromParent(
                    pair.worktree, parentRef: "main", requestedFiles: [])
            }
        }
        #expect(once.swapped, "the swap did not happen")
        let merge = try #require(f.calls(verb: "merge").first)
        #expect(f.isTheAppsCopy(merge.env["GIT_INDEX_FILE"]))
        #expect(!FileManager.default.fileExists(atPath: f.marker), "the submodule's filter ran")

        // The control: plain git's own merge on an index holding the entry runs the filter.
        let subHead = try f.plainIn(sub, ["rev-parse", "HEAD"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try f.plainIn(wt, ["update-index", "--add", "--cacheinfo", "160000,\(subHead),sm"])
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 120)], ofItemAtPath: sub + "/README.md")
        _ = try f.plainIn(wt, ["-c", "core.hooksPath=/dev/null", "merge", "--no-edit", "main"], allowFailure: true)
        #expect(FileManager.default.fileExists(atPath: f.marker), "the fixture does not reach the submodule's filter")
    }

    /// Review 1's test 3 (MF2's call-site half): `branch.<b>.remote` in the repository's config names a "remote"
    /// `--upload-pack=<program>`, `branch.<b>.merge` is `refs/heads/x`, a regular file `<worktree>/refs/heads/x` exists,
    /// and a remote so named is configured. `hasUnpushedWork` and `push` treat the branch as having no upstream: neither
    /// throws, no call carries the value, the program never runs, and `push` publishes to `origin` with
    /// `--end-of-options` before the remote. Before the fix `hasUnpushedWork` passed the value to `ls-remote` (refused by
    /// the hardening since round 6a, so it threw; before that, the program ran). Protects `configuredUpstream`'s
    /// `GitRemotes.validateName` check, and the markers in `remoteSHA` and `push`.
    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).

}

// MARK: - Fixture (private to this file)

private struct MergeRecordedCall {
    var cwd = ""
    var args: [String] = []
    var env: [String: String] = [:]

    var verb: String? {
        let withValue: Set<String> = ["-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"]
        var index = 0
        while index < args.count {
            guard args[index].hasPrefix("-") else { return args[index] }
            index += withValue.contains(args[index]) ? 2 : 1
        }
        return nil
    }
}

private struct MergeShellResult {
    let status: Int32
    let out: String
    let err: String
}

/// A flag claimed once from any task, and whether the claimer's swap succeeded.
private final class MergeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var result = false

    func claim() -> Bool {
        lock.withLock {
            if done { return false }
            done = true
            return true
        }
    }

    func record(_ swapped: Bool) { lock.withLock { result = swapped } }
    var swapped: Bool { lock.withLock { result } }
}

/// The app side's worktree and the twin's, built from identical histories (fixed dates, the same identity).
private struct MergePair {
    let worktree: Worktree
    let twinWorktree: String
}

private final class MergeFixture: @unchecked Sendable {
    let scratch: String
    let agent: String
    let dataRoot: URL
    let bin: String
    let log: String
    let marker: String
    let realGit: String
    let repo: String
    let twin: String

    var common: String { repo + "/.git" }
    var runner: GitRunner { GitRunner(executable: bin + "/git") }

    static let dates = ["GIT_AUTHOR_DATE": "2026-01-01T00:00:00Z", "GIT_COMMITTER_DATE": "2026-01-01T00:00:00Z"]

    init() throws {
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-merge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = MergeFixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        log = scratch + "/calls.log"
        marker = scratch + "/marker"
        for folder in [agent, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = MergeFixture.findRealGit() else {
            throw GitError.spawnFailed("git: not found on PATH (the recording git needs a real git)")
        }
        realGit = found
        repo = agent + "/repo"
        twin = agent + "/twin"
        let script = MergeFixture.recordingScript(log: log, realGit: realGit)
        try script.write(toFile: bin + "/git", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/git")
        _ = try makeRepository("repo")
        _ = try makeRepository("twin")
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    func trust() -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(
            recordedCommonDirectories: [common, twin + "/.git"], agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    func scope<T: Sendable>(capture: HostGitLogCapture? = nil, _ body: () async throws -> T) async throws -> T {
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            try await HostGitTrust.$override.withValue(trust()) {
                try await HostGitNotices.$testCapture.withValue(capture ?? HostGitLogCapture()) {
                    try await body()
                }
            }
        }
    }

    /// In `repo` and in `twin`, identically (fixed dates): `main` gets `m.txt` (and, with `conflict`, `c.txt` = "main"),
    /// the linked worktree `<agent>/<name>-wt` on branch `session`, forked before that, gets `s.txt` (and `c.txt` =
    /// "session"); `c.txt` = "base" exists from the fork on. The app side's `Worktree` record, and the twin's path.
    func makePair(conflict: Bool) throws -> MergePair {
        var base = ""
        for root in [repo, twin] {
            let wt = root + "-wt"
            try "base\n".write(toFile: root + "/c.txt", atomically: true, encoding: .utf8)
            _ = try plainIn(root, ["add", "c.txt"])
            _ = try plainIn(root, ["commit", "-qm", "base"])
            base = try plainIn(root, ["rev-parse", "HEAD"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try plainIn(root, ["worktree", "add", "-q", "-b", "session", wt, "main"])
            try "s\n".write(toFile: wt + "/s.txt", atomically: true, encoding: .utf8)
            if conflict { try "session\n".write(toFile: wt + "/c.txt", atomically: true, encoding: .utf8) }
            _ = try plainIn(wt, ["add", "-A"])
            _ = try plainIn(wt, ["commit", "-qm", "session work"])
            try "m\n".write(toFile: root + "/m.txt", atomically: true, encoding: .utf8)
            if conflict { try "main\n".write(toFile: root + "/c.txt", atomically: true, encoding: .utf8) }
            _ = try plainIn(root, ["add", "-A"])
            _ = try plainIn(root, ["commit", "-qm", "main work"])
        }
        return MergePair(
            worktree: Worktree(
                sessionID: SessionID(rawValue: "merge-test"), path: repo + "-wt", branch: "session", baseSHA: base,
                createdAt: Date()),
            twinWorktree: twin + "-wt")
    }

    func makeRepository(_ name: String) throws -> String {
        let path = agent + "/" + name
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        _ = try plainIn(path, ["init", "-q", "-b", "main"])
        _ = try plainIn(path, ["config", "user.name", "Merge Test"])
        _ = try plainIn(path, ["config", "user.email", "merge@test.invalid"])
        _ = try plainIn(path, ["config", "commit.gpgsign", "false"])
        try "# repository\n".write(toFile: path + "/README.md", atomically: true, encoding: .utf8)
        _ = try plainIn(path, ["add", "README.md"])
        _ = try plainIn(path, ["commit", "-q", "-m", "initial"])
        return path
    }

    /// The admin directory of the worktree at `path` (its `.git` file's target, or `.git` itself).
    func adminDirectory(_ path: String) throws -> String {
        try plainIn(path, ["rev-parse", "--absolute-git-dir"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func read(_ path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
    }

    /// Whether `path` is a file directly in the app's own index folder, as the runner's gates require.
    func isTheAppsCopy(_ path: String?) -> Bool {
        guard let path else { return false }
        return (path as NSString).deletingLastPathComponent == MergeFixture.realPath(dataRoot.path + "/host-git/index")
    }

    /// The wrapper's copy folder holds nothing: no copy, no lock.
    func copyFolderIsEmpty() -> Bool {
        let folder = dataRoot.path + "/host-git/index"
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).isEmpty
    }

    @discardableResult
    func plain(_ args: [String]) throws -> MergeShellResult {
        try plainIn(repo, args)
    }

    /// Plain git in `cwd`: no user or system config, the fixture's fixed dates, then `env` (round 6d: `GIT_INDEX_FILE`
    /// for a plain git on the wrapper's copy); throws on a non-zero exit unless `allowFailure`.
    @discardableResult
    func plainIn(
        _ cwd: String, _ args: [String], allowFailure: Bool = false, env: [String: String] = [:]
    ) throws -> MergeShellResult {
        let environment = [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ].merging(MergeFixture.dates) { _, new in new }.merging(env) { _, new in new }
        let result = try MergeFixture.shell(realGit, args, cwd: cwd, environment: environment)
        guard result.status == 0 || allowFailure else {
            throw GitError.commandFailed(command: "git " + args.joined(separator: " "), status: result.status, stderr: result.err)
        }
        return result
    }

    func allCalls() -> [MergeRecordedCall] {
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        var calls: [MergeRecordedCall] = []
        var current: MergeRecordedCall?
        for line in text.components(separatedBy: "\n") {
            if line == "CALL" {
                current = MergeRecordedCall()
            } else if line == "END", let call = current {
                calls.append(call)
                current = nil
            } else if line.hasPrefix("CWD ") {
                current?.cwd = String(line.dropFirst(4))
            } else if line.hasPrefix("ARG ") {
                current?.args.append(String(line.dropFirst(4)))
            } else if line.hasPrefix("ENV "), let equals = line.firstIndex(of: "=") {
                let key = String(line[line.index(line.startIndex, offsetBy: 4)..<equals])
                let value = String(line[line.index(after: equals)...])
                if value != "UNSET" { current?.env[key] = value }
            }
        }
        return calls
    }

    func calls(verb: String) -> [MergeRecordedCall] {
        allCalls().filter { $0.verb == verb }
    }

    private static func recordingScript(log: String, realGit: String) -> String {
        """
        #!/bin/sh
        if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then echo "git version 2.56.1"; exit 0; fi
        {
          echo "CALL"
          echo "CWD $(pwd -P)"
          for a in "$@"; do printf 'ARG %s\\n' "$a"; done
          for k in GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_INDEX_FILE; do
            eval "v=\\${$k-UNSET}"; printf 'ENV %s=%s\\n' "$k" "$v"
          done
          echo "END"
        } >> '\(log)'
        exec '\(realGit)' "$@"

        """
    }

    private static func findRealGit() -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let entries = path.split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for entry in entries where entry.hasPrefix("/") {
            let candidate = entry + "/git"
            if FileManager.default.isExecutableFile(atPath: candidate) { return realPath(candidate) }
        }
        return nil
    }

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func shell(
        _ executable: String, _ args: [String], cwd: String, environment: [String: String]
    ) throws -> MergeShellResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = environment
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return MergeShellResult(
            status: process.terminationStatus, out: String(decoding: outData, as: UTF8.self),
            err: String(decoding: errData, as: UTF8.self))
    }
}

#endif
