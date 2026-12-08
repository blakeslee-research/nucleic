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

// Part C of slice H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.6, 3.6.6, 3.7 and 5.3 C): the rule's
// behaviour with real git, in throwaway repositories under a fresh temporary directory, with marker programs that only append
// a word to a file in it. Each command line is built here from `HostGitHardening.prepare`'s output and spawned directly (the
// app's runner is not used). For a profiled call the test's `S` is the repository's own git directory, so git reads the
// hostile repository config and only the pins and the verb flags stand between it and a program: these tests prove the first
// line, not the profile (parts R1 and R6 prove that). The suite reaches part A's types, `GitCredentialPolicy` and part C's
// own code only.

#if !os(Windows)
@Suite("Host git hardening: real git")
struct HostGitHardeningGitBehaviourTests {
    // MARK: Pins against repository programs (3.6.1)

    @Test func hooksPinnedForCommitWorktreeAddUpdateRef() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        for event in ["pre-commit", "prepare-commit-msg", "commit-msg", "post-commit", "post-checkout",
                      "reference-transaction", "post-index-change", "pre-auto-gc"] {
            try sandbox.installHook(event, in: repo)
        }
        try sandbox.write(repo + "/b.txt", "b\n")
        sandbox.clearMarkers()

        let calls: [[String]] = [
            ["add", "b.txt"], ["commit", "-q", "-m", "b"], ["worktree", "add", "-q", sandbox.root + "/wt", "-b", "wt"],
            ["update-ref", "refs/heads/x", "HEAD"],
        ]
        for call in calls {
            let result = try sandbox.hardened(call, in: repo)
            #expect(result.status == 0, "\(call): \(result.stderr)")
        }
        #expect(sandbox.markers().isEmpty)
        #expect(FileManager.default.fileExists(atPath: sandbox.root + "/wt/b.txt"))
        #expect(try sandbox.plain(["rev-parse", "refs/heads/x"], in: repo).stdout == sandbox.plain(["rev-parse", "HEAD"], in: repo).stdout)

        // Control: the hooks are live.
        try sandbox.plain(["update-ref", "refs/heads/y", "HEAD"], in: repo)
        #expect(sandbox.markers().contains("reference-transaction"))
    }

    @Test func inertQueriesRunNothingWithHostileConfig() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        try sandbox.write(repo + "/.gitattributes", "* filter=evil diff=evil merge=evil\n")
        try sandbox.setup(["add", ".gitattributes"], in: repo)
        try sandbox.setup(["commit", "-q", "-m", "attributes"], in: repo)
        for event in HostGitHardening.hookEvents {
            try sandbox.installHook(event, in: repo)
            try sandbox.setup(["config", "hook.\(event).command", sandbox.marker("configured-\(event)")], in: repo)
            try sandbox.setup(["config", "hook.decoy-\(event).event", event], in: repo)
            try sandbox.setup(["config", "hook.decoy-\(event).command", sandbox.marker("decoy-\(event)")], in: repo)
        }
        let hostile: [(String, String)] = try [
            ("core.fsmonitor", sandbox.marker("fsmonitor")),
            ("filter.evil.clean", sandbox.marker("clean", passStdin: true)),
            ("filter.evil.smudge", sandbox.marker("smudge", passStdin: true)),
            ("merge.evil.driver", sandbox.marker("merge-driver")),
            ("diff.evil.textconv", sandbox.marker("textconv")),
            ("diff.evil.command", sandbox.marker("diff-command")),
            ("diff.external", sandbox.marker("external-diff")),
            ("core.pager", sandbox.marker("pager")),
            ("remote.origin.url", "https://example.invalid/project.git"),
        ]
        for (key, value) in hostile {
            try sandbox.setup(["config", key, value], in: repo)
        }
        try sandbox.write(repo + "/a.txt", "touched\n")
        sandbox.clearMarkers()

        let calls: [[String]] = [
            ["rev-parse", "--git-dir"], ["rev-parse", "--git-common-dir"], ["rev-parse", "--show-toplevel"],
            ["rev-parse", "--path-format=absolute", "--git-common-dir"], ["rev-parse", "--show-object-format"],
            ["rev-parse", "--is-inside-work-tree"], ["rev-parse", "--is-bare-repository"], ["rev-parse", "--show-cdup"],
            ["rev-parse", "--git-path", "hooks"], ["rev-parse", "--is-shallow-repository"],
            ["worktree", "list"], ["worktree", "list", "--porcelain"],
        ]
        for call in calls {
            #expect(HostGitHardening.profileKind(of: call, hasLocation: true) == .inertQuery, "\(call)")
            let result = try sandbox.hardened(call, in: repo)
            #expect(result.status == 0, "\(call): \(result.stderr)")
        }
        // Changed on purpose in round 6e (review A2, finding D; the wiring step): the `config` and `remote` reads run under
        // the profile now (as plain git they followed the repository's `include.path`). They still succeed and run nothing.
        let profiledReads: [[String]] = [
            ["config", "--list"], ["config", "--get", "remote.origin.url"], ["config", "--get-regexp", "^remote\\."],
            ["config", "core.bare"], ["remote"], ["remote", "-v"], ["remote", "get-url", "origin"],
        ]
        for call in profiledReads {
            #expect(HostGitHardening.profileKind(of: call, hasLocation: true) == .appOwned, "\(call)")
            let result = try sandbox.hardened(call, in: repo)
            #expect(result.status == 0, "\(call): \(result.stderr)")
        }
        #expect(try sandbox.hardened(["rev-parse", "--show-toplevel"], in: repo).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines) == repo)
        #expect(sandbox.markers().isEmpty, "\(sandbox.markers())")
    }

    @Test func signingDataKeysDoNotSign() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        try sandbox.write(sandbox.root + "/signing-key.pub", "ssh-ed25519 VALUE-MARKER-1 tests\n")
        for (key, value) in [("commit.gpgsign", "true"), ("gpg.format", "ssh"),
                             ("user.signingkey", sandbox.root + "/signing-key.pub")] {
            try sandbox.setup(["config", key, value], in: repo)
        }
        try sandbox.setup(["config", "gpg.ssh.program", sandbox.marker("ssh-sign", exitCode: 1)], in: repo)
        sandbox.clearMarkers()

        let result = try sandbox.hardened(["commit", "-q", "--allow-empty", "-m", "unsigned"], in: repo)
        #expect(result.status == 0, "\(result.stderr)")
        let object = try sandbox.plain(["cat-file", "commit", "HEAD"], in: repo).stdout
        #expect(object.contains("unsigned"))
        #expect(!object.contains("gpgsig"))
        #expect(sandbox.markers().isEmpty)

        // Control: the repository's signing program is live.
        try sandbox.plain(["commit", "-q", "--allow-empty", "-m", "signed"], in: repo)
        #expect(sandbox.markers().contains("ssh-sign"))
    }

    // MARK: Transports (3.7, 3.6.2)

    @Test func fileTransportBlockedByDefault() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        let remote = sandbox.root + "/remote.git"
        try sandbox.setup(["init", "-q", "--bare", remote], in: sandbox.root)
        try sandbox.setup(["remote", "add", "origin", remote], in: repo)
        try sandbox.setup(["config", "remote.origin.uploadpack", sandbox.marker("upload-pack", exitCode: 1)], in: repo)
        sandbox.clearMarkers()

        let fetch = try sandbox.hardened(["fetch", "origin"], in: repo)
        #expect(fetch.status != 0)
        #expect(fetch.stderr.contains("transport 'file' not allowed"), "\(fetch.stderr)")
        let push = try sandbox.hardened(["push", "origin", "HEAD:refs/heads/main"], in: repo)
        #expect(push.status != 0)
        #expect(sandbox.markers().isEmpty)
    }

    @Test func coreWorktreeRedirectIgnored() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.repository()
        let elsewhere = sandbox.root + "/elsewhere"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        try sandbox.write(elsewhere + "/elsewhere.txt", "x\n")
        try sandbox.write(repo + "/here.txt", "x\n")
        try sandbox.setup(["config", "core.worktree", elsewhere], in: repo)

        let status = try sandbox.hardened(["status", "--porcelain"], in: repo)
        #expect(status.status == 0, "\(status.stderr)")
        #expect(status.stdout.contains("here.txt"))
        #expect(!status.stdout.contains("elsewhere.txt"))
    }

    // MARK: LFS (row d3, 3.11)

    @Test func lfsFilterPinnedOverLocalOverride() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let repo = try sandbox.lfsRepository()
        // The repository's own commands, `process` included (git prefers it to clean and smudge).
        for name in ["clean", "smudge", "process"] {
            try sandbox.setup(["config", "filter.lfs.\(name)", sandbox.marker("repository-lfs", passStdin: true)], in: repo)
        }
        try sandbox.setup(["config", "filter.lfs.required", "true"], in: repo)
        // The user's filter in the shape `git lfs install` writes: clean, smudge, process and required. git runs clean and
        // smudge only while `process` is unset, so the user's process filter is the program that runs.
        let user = try sandbox.marker("user-lfs", passStdin: true)
        let userProcess = sandbox.bin + "/process-user-lfs"
        try sandbox.processFilter(userProcess, word: "user-lfs")
        var programs = HostGitUserPrograms.none
        programs.lfsFilter = [HostGitKeyValue(key: "filter.lfs.clean", value: user),
                              HostGitKeyValue(key: "filter.lfs.smudge", value: user),
                              HostGitKeyValue(key: "filter.lfs.process", value: userProcess),
                              HostGitKeyValue(key: "filter.lfs.required", value: "true")]
        try sandbox.write(repo + "/data.bin", "content\n")
        sandbox.clearMarkers()

        let add = try sandbox.hardened(["add", "data.bin"], in: repo, programs: programs)
        #expect(add.status == 0, "\(add.stderr)")
        #expect(sandbox.markers().contains("user-lfs"))
        #expect(!sandbox.markers().contains("repository-lfs"))
    }

    // MARK: Submodules (3.6.1's survey, H3-D31)

    // MARK: Submodules: the status children of review 5's M1 (h3-c-fix-2)

    // `rebase.autostash` (here from the repository's config and from `-c`, so the flag does not lean on the key being
    // left out of the profile) makes a rebase on a dirty tree run `stash create` and `stash apply`, which run the
    // submodule's filter. Protects the `rebase` case of `verbFlags`.
    @Test func rebaseNeverAutostashes() async throws {
        let sandbox = try await GitSandbox.make()
        defer { sandbox.remove() }
        let superproject = try sandbox.superprojectWithFilteredSubmodule()
        let submodule = superproject + "/sub"
        try sandbox.setup(["config", "rebase.autostash", "true"], in: superproject)
        try sandbox.write(superproject + "/a.txt", "dirty\n")
        let call = ["-c", "rebase.autostash=true", "rebase", "other"]

        let trace = sandbox.root + "/trace.txt"
        let result = try sandbox.hardened(call, in: superproject, caller: ["GIT_TRACE": trace])
        #expect(result.status != 0, "a dirty tree is refused without the autostash")
        #expect(sandbox.markers().isEmpty, "\(sandbox.markers())")
        #expect(!sandbox.traced(trace).contains("stash create"))
        #expect(try String(contentsOfFile: superproject + "/a.txt", encoding: .utf8) == "dirty\n")

        // Control: plain git autostashes and the submodule's filter runs.
        try sandbox.touch(submodule + "/s.txt")
        sandbox.clearMarkers()
        let plain = try sandbox.plain(call, in: superproject)
        #expect(plain.status == 0, "\(plain.stderr)")
        #expect(sandbox.markers().contains("submodule-clean"))
    }

    // Statements of fact about git that the gates in other files (the runner's, the index guard's) rely on: no flag or pin
    // of this file stops them (h3-c-fix-2, section A). If one of these starts failing, git changed: re-check those gates.

    // MARK: The index's threads and the environment (h3-c-fix-2, items 2 and 3)

    // Review 4, SF1: above one thread git reads the index at the offsets of its own `IEOT` extension. A 30,000-entry index

    // MARK: Classes (H3-D43)

    // MARK: The object store (3.6.4, H3-D80)

    // MARK: e7 (3.6.6)

}

// MARK: - Helpers (private to this file)

private struct GitOutput {
    let status: Int32
    let stdout: String
    let stderr: String

    var trimmed: String { stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
}

private enum GitSandboxError: Error, CustomStringConvertible {
    case noGit
    case setupFailed([String], String)

    var description: String {
        switch self {
        case .noGit: return "no git found on PATH"
        case .setupFailed(let arguments, let stderr): return "git \(arguments.joined(separator: " ")) failed: \(stderr)"
        }
    }
}

/// A throwaway directory with a git, marker programs that append a word to `markers.log`, and a fake `HOME`.
private struct GitSandbox {
    let root: String
    let git: HostGitExecutable
    let processPath: String
    let trust: HostGitTrustSnapshot

    var home: String { root + "/home" }
    var bin: String { root + "/bin" }
    var markerLog: String { root + "/markers.log" }
    var emptyGlobal: String { root + "/empty-global" }

    static func make() async throws -> GitSandbox {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("hostgit-behaviour-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let root = canonical(base.path)
        for folder in ["home", "bin", "io"] {
            try FileManager.default.createDirectory(atPath: root + "/" + folder, withIntermediateDirectories: true)
        }
        FileManager.default.createFile(atPath: root + "/home/.gitconfig", contents: Data())
        FileManager.default.createFile(atPath: root + "/empty-global", contents: Data())
        let processPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let trust = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])
        let searchPath = HostGitExecutables.filteredSearchPath(processPath, trust: trust)
        guard let git = await HostGitExecutables.git(searchPath: searchPath, trust: trust) else {
            try? FileManager.default.removeItem(atPath: root)
            throw GitSandboxError.noGit
        }
        return GitSandbox(root: root, git: git, processPath: processPath, trust: trust)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: root)
    }

    // MARK: Files and markers

    func write(_ path: String, _ contents: String) throws {
        try Data(contents.utf8).write(to: URL(fileURLWithPath: path))
    }

    func script(_ path: String, _ contents: String) throws {
        try write(path, contents)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    /// New stat data for an unchanged file, different at every call.
    func touch(_ path: String) throws {
        let date = Date().addingTimeInterval(-Double.random(in: 10_000...10_000_000))
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
    }

    /// A program that appends `word` to the marker log, copies its input to its output when `passStdin` (a filter), and
    /// exits with `exitCode`.
    @discardableResult
    func marker(_ word: String, exitCode: Int = 0, passStdin: Bool = false) throws -> String {
        let path = bin + "/marker-" + word
        try script(path, "#!/bin/sh\necho \(word) >> '\(markerLog)'\n" + (passStdin ? "cat\n" : "") + "exit \(exitCode)\n")
        return path
    }

    /// A long-running filter program (`filter.<d>.process`) at `path` for ONE `clean` request: appends `word` and
    /// `<word>-args=<its arguments>` to the marker log, writes git's handshake, its capabilities and a successful empty
    /// result in advance (pkt-lines; git reads each answer after its own request), then reads its input to the end. It
    /// parses nothing, so it serves a single staged file.
    func processFilter(_ path: String, word: String) throws {
        let packets = ["0016git-filter-server\\n000eversion=2\\n0000",
                       "0015capability=clean\\n0016capability=smudge\\n0000",
                       "0013status=success\\n0000", "0000", "0000"]
        try script(path, "#!/bin/sh\necho \(word) >> '\(markerLog)'\necho \"\(word)-args=$*\" >> '\(markerLog)'\n"
            + "printf '%b' " + packets.map { "'\($0)'" }.joined(separator: " ") + "\nexec cat >/dev/null\n")
    }

    /// A credential helper that appends `word` to the marker log and answers `get` with `username`.
    func helper(_ word: String, username: String) throws -> String {
        let path = bin + "/helper-" + word
        try script(path, "#!/bin/sh\necho \(word) >> '\(markerLog)'\nif [ \"$1\" = get ]; then\n"
            + "  echo username=\(username)\n  echo password=VALUE-MARKER-1\nfi\nexit 0\n")
        return path
    }

    func markers() -> [String] {
        guard let text = try? String(contentsOfFile: markerLog, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    func clearMarkers() {
        try? FileManager.default.removeItem(atPath: markerLog)
    }

    func installHook(_ event: String, in repo: String, word: String? = nil) throws {
        let hooks = try setup(["rev-parse", "--path-format=absolute", "--git-path", "hooks"], in: repo).trimmed
        try FileManager.default.createDirectory(atPath: hooks, withIntermediateDirectories: true)
        try script(hooks + "/" + event, "#!/bin/sh\necho \(word ?? event) >> '\(markerLog)'\nexit 0\n")
    }

    // MARK: Repositories

    /// `<root>/<name>` with one commit on `main`.
    func repository(_ name: String = "repo") throws -> String {
        let repo = root + "/" + name
        try setup(["init", "-q", "-b", "main", repo], in: root)
        try write(repo + "/a.txt", "one\n")
        try setup(["add", "a.txt"], in: repo)
        try setup(["commit", "-q", "-m", "one"], in: repo)
        return repo
    }

    /// A repository whose committed `.gitattributes` gives `*.bin` to the `lfs` filter.
    func lfsRepository() throws -> String {
        let repo = try repository()
        try write(repo + "/.gitattributes", "*.bin filter=lfs diff=lfs merge=lfs -text\n")
        try setup(["add", ".gitattributes"], in: repo)
        try setup(["commit", "-q", "-m", "lfs"], in: repo)
        return repo
    }

    /// `<root>/superproject` with the submodule `sub` (a clone of `<root>/sub-origin`), committed.
    func superprojectWithSubmodule() throws -> String {
        let origin = try repository("sub-origin")
        try write(origin + "/s.txt", "s\n")
        try setup(["add", "s.txt"], in: origin)
        try setup(["commit", "-q", "-m", "s"], in: origin)
        let superproject = try repository("superproject")
        try setup(["-c", "protocol.file.allow=always", "submodule", "--quiet", "add", origin, "sub"], in: superproject)
        try setup(["commit", "-q", "-m", "submodule"], in: superproject)
        return superproject
    }

    /// Review 5's fixture (`exp12.sh`): `superprojectWithSubmodule()` whose submodule `sub` is populated, says
    /// `ignore = none` in the committed `.gitmodules`, assigns `*.txt` to the filter `evil` in its own committed
    /// `.gitattributes`, and defines `filter.evil.clean` (marker `submodule-clean`) in ITS OWN config; a branch `other` one
    /// commit apart from `main`, which has one more; `sub/s.txt` stat-dirty; no markers.
    func superprojectWithFilteredSubmodule() throws -> String {
        let superproject = try superprojectWithSubmodule()
        let submodule = superproject + "/sub"
        try write(submodule + "/.gitattributes", "*.txt filter=evil\n")
        try setup(["add", ".gitattributes"], in: submodule)
        try setup(["commit", "-q", "-m", "attributes"], in: submodule)
        try setup(["config", "-f", ".gitmodules", "submodule.sub.ignore", "none"], in: superproject)
        try setup(["add", "sub", ".gitmodules"], in: superproject)
        try setup(["commit", "-q", "-m", "ignore none"], in: superproject)
        try setup(["branch", "other"], in: superproject)
        try setup(["checkout", "-q", "other"], in: superproject)
        try write(superproject + "/b.txt", "b\n")
        try setup(["add", "b.txt"], in: superproject)
        try setup(["commit", "-q", "-m", "other"], in: superproject)
        try setup(["checkout", "-q", "main"], in: superproject)
        try write(superproject + "/c.txt", "c\n")
        try setup(["add", "c.txt"], in: superproject)
        try setup(["commit", "-q", "-m", "c"], in: superproject)
        try setup(["config", "filter.evil.clean", marker("submodule-clean", passStdin: true)], in: submodule)
        try touch(submodule + "/s.txt")
        clearMarkers()
        return superproject
    }

    /// The text of a `GIT_TRACE` file, or "" when git wrote none.
    func traced(_ path: String) -> String {
        (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    }

    func location(_ repo: String) -> HostGitLocation {
        HostGitLocation(workTree: repo, gitDirectory: repo + "/.git", commonDirectory: repo + "/.git", isLinkedWorktree: false)
    }

    // MARK: Running git

    /// The environment of plain (setup and control) runs: the fake `HOME`, no system config.
    private var plainEnvironment: [String: String] {
        [
            "PATH": processPath, "HOME": home, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": home + "/.gitconfig",
            "GIT_AUTHOR_NAME": "Nucleic Tests", "GIT_AUTHOR_EMAIL": "tests@example.invalid",
            "GIT_COMMITTER_NAME": "Nucleic Tests", "GIT_COMMITTER_EMAIL": "tests@example.invalid",
            "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C",
        ]
    }

    /// Plain git, unhardened; the status is the caller's to check.
    @discardableResult
    func plain(_ arguments: [String], in cwd: String, stdin: String? = nil,
               environment: [String: String] = [:]) throws -> GitOutput {
        try run(git.path, arguments, environment: plainEnvironment.merging(environment) { _, new in new }, cwd: cwd,
                stdin: stdin)
    }

    /// Plain git that must succeed.
    @discardableResult
    func setup(_ arguments: [String], in cwd: String) throws -> GitOutput {
        let result = try plain(arguments, in: cwd)
        guard result.status == 0 else { throw GitSandboxError.setupFailed(arguments, result.stderr) }
        return result
    }

    /// The command `HostGitHardening.prepare` gives for `arguments` in `repo`. A profiled call's `S` is the repository's
    /// own git directory, with an empty global file.
    func prepared(
        _ arguments: [String], in repo: String, programs: HostGitUserPrograms = .none, caller: [String: String] = [:],
        policy: HostGitSpawnPolicy = .standard, gitLFSPath: String? = nil, exempt: Bool = false,
        inherited extra: [String: String] = [:]
    ) throws -> HostGitPreparedCommand {
        let place = location(repo)
        let kind = HostGitHardening.profileKind(of: arguments, hasLocation: true)
        let read = kind == .appOwned
            ? HostGitReadLocation(commonDirectory: place.commonDirectory, globalConfigPath: emptyGlobal,
                                  requiredFilters: [], isPartialClone: false, partialCloneFetchMatchesPlainGit: true,
                                  stagingUnavailable: nil)
            : nil
        var inherited = plainEnvironment.merging(extra) { _, new in new }
        inherited["GIT_CONFIG_NOSYSTEM"] = nil
        let request = HostGitSpawnRequest(
            executable: git, isGit: true, arguments: arguments, callerEnvironment: caller,
            inheritedEnvironment: inherited, cwd: repo, location: place, profileKind: kind, readLocation: read,
            noLocationGlobalConfigPath: emptyGlobal, userPrograms: programs, gitLFSPath: gitLFSPath, policy: policy,
            trust: trust, extraPins: [], keepsRepositoryPrograms: exempt)
        return try HostGitHardening.prepare(request).get()
    }

    /// A prepared command (possibly altered by the test), spawned as `hardened` spawns one.
    func spawn(_ command: HostGitPreparedCommand, in cwd: String) throws -> GitOutput {
        try run(command.executablePath, command.arguments, environment: command.environment, cwd: cwd, stdin: nil)
    }

    /// git as the rule starts it.
    func hardened(
        _ arguments: [String], in repo: String, programs: HostGitUserPrograms = .none, caller: [String: String] = [:],
        policy: HostGitSpawnPolicy = .standard, gitLFSPath: String? = nil, exempt: Bool = false, stdin: String? = nil,
        inherited: [String: String] = [:]
    ) throws -> GitOutput {
        let command = try prepared(arguments, in: repo, programs: programs, caller: caller, policy: policy,
                                   gitLFSPath: gitLFSPath, exempt: exempt, inherited: inherited)
        return try run(command.executablePath, command.arguments, environment: command.environment, cwd: repo,
                       stdin: stdin)
    }

    private func run(_ executable: String, _ arguments: [String], environment: [String: String], cwd: String,
                     stdin: String?) throws -> GitOutput {
        let id = UUID().uuidString
        let outPath = root + "/io/out-" + id
        let errPath = root + "/io/err-" + id
        FileManager.default.createFile(atPath: outPath, contents: Data())
        FileManager.default.createFile(atPath: errPath, contents: Data())
        let out = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
        let err = try FileHandle(forWritingTo: URL(fileURLWithPath: errPath))
        defer {
            try? out.close()
            try? err.close()
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.standardOutput = out
        process.standardError = err
        if let stdin {
            let inPath = root + "/io/in-" + id
            try write(inPath, stdin)
            process.standardInput = try FileHandle(forReadingFrom: URL(fileURLWithPath: inPath))
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        try process.run()
        process.waitUntilExit()
        return GitOutput(
            status: process.terminationStatus,
            stdout: (try? String(contentsOfFile: outPath, encoding: .utf8)) ?? "",
            stderr: (try? String(contentsOfFile: errPath, encoding: .utf8)) ?? "")
    }

    private static func canonical(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
#endif
