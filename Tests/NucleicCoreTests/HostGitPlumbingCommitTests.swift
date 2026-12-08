// Round 6d (delta review 8 F2, F3 and (C); honest-use review H1-4 and section 7 rule 4): the app's one plumbing commit,
// `HostGitPlumbingCommit` (Sources/NucleicCore/Git/HostGitPlumbingCommit.swift). Real git in throwaway repositories
// under a fresh temporary folder; a "twin" repository made with plain git (`PlumbingGit.plain`, never the app's runner)
// stands for what the porcelain `commit` recorded. The `.hostGitTestTrust` trait gives every test its own data root, and
// the trust snapshot is injected (the repositories are located without being recorded). POSIX only (links, `ssh-keygen`).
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

@Suite("round 6d: the one plumbing commit", .hostGitTestTrust)
struct HostGitPlumbingCommitTests {
    /// The messages the app commits with, as the `-m` paragraphs it passes (a title, trailing blanks, blank runs, CRLF,
    /// non-ASCII, a leading `#`, the trailer paragraph, with and without a final newline).
    static let messages: [[String]] = [
        ["Nucleic: Fix the thing"],
        ["Nucleic: title with trailing spaces   "],
        ["multi\nline  \n\n\n\nbody\t\n"],
        ["\n\n  leading blank\n"],
        ["Nucleic: caf\u{E9} \u{2014} na\u{EF}ve \u{65E5}\u{672C}\u{8A9E} \u{1F680}"],
        ["# starts with hash\nnext"],
        ["msg", "Nucleic-Promote: 1\nNucleic-Session: abc\nCo-authored-by: Nucleic <nucleic@example.invalid>"],
        ["msg with CRLF\r\nsecond\r\n", "Nucleic-Promote: 1\nCo-authored-by: X <x@example.invalid>"],
        ["WIP (archived worktree cleanup)"],
        ["ends with newline\n"],
    ]

    /// Each unfinished operation refuses with `operationInProgress` (and its M17 notice, occasion as given), and nothing
    /// is committed: HEAD and the index stay. Protects `operationMarkers`/`refuseUnfinishedOperation`. Before round 6d no
    /// look ran: a porcelain commit beside `MERGE_HEAD` made a merge commit.
    @Test(arguments: [
        ("MERGE_HEAD", false, HostGitPendingOperation.merge),
        ("CHERRY_PICK_HEAD", false, .cherryPick),
        ("REVERT_HEAD", false, .revert),
        ("rebase-merge", true, .rebase),
        ("rebase-apply", true, .rebase),
        ("sequencer", true, .cherryPick),
    ])
    func everyUnfinishedOperationRefuses(marker: String, isFolder: Bool, operation: HostGitPendingOperation) async throws {
        let fixture = try PlumbingFixture()
        defer { fixture.remove() }
        let head = try PlumbingGit.plain(["rev-parse", "HEAD"], in: fixture.app)
        try PlumbingGit.write("f.txt", "changed\n", in: fixture.app)
        try PlumbingGit.plain(["add", "f.txt"], in: fixture.app)
        let planted = fixture.app + "/.git/" + marker
        if isFolder {
            try FileManager.default.createDirectory(atPath: planted, withIntermediateDirectories: true)
        } else {
            try Data((head + "\n").utf8).write(to: URL(fileURLWithPath: planted))
        }
        let capture = HostGitLogCapture()
        do {
            _ = try await HostGitNotices.$testCapture.withValue(capture) {
                try await fixture.withTrust {
                    try await HostGitPlumbingCommit.commit(
                        git: GitRunner(), workTree: fixture.app, expecting: .branch("main"), indexEnvironment: [:], paragraphs: ["m"],
                        commitFlags: ["-c", "commit.gpgsign=false"], commitEnvironment: [:], occasion: .ship)
                }
            }
            Issue.record("expected a refusal for \(marker)")
        } catch HostGitRefusal.operationInProgress(let refused, let occasion, _) {
            #expect(refused == operation)
            #expect(occasion == .ship)
        }
        #expect(try PlumbingGit.plain(["rev-parse", "HEAD"], in: fixture.app) == head)
        #expect(try PlumbingGit.plain(["diff", "--cached", "--name-only"], in: fixture.app) == "f.txt")
        #expect(capture.notices.contains {
            $0.kind == .operationInProgress && $0.verb == operation.rawValue && $0.detail == "ship"
        })
    }

    /// Nothing staged is `.unchanged` (what `diff --cached --quiet` answered); a HEAD that moved after the caller read it
    /// fails the swap and moves nothing. Protects step 4 and the compare-and-swap of step 6.
    @Test func nothingStagedIsUnchangedAndAStaleHeadMovesNothing() async throws {
        let fixture = try PlumbingFixture()
        defer { fixture.remove() }
        let head = try PlumbingGit.plain(["rev-parse", "HEAD"], in: fixture.app)
        let same = try await fixture.withTrust {
            try await HostGitPlumbingCommit.commit(
                git: GitRunner(), workTree: fixture.app, expecting: .branch("main"), indexEnvironment: [:], paragraphs: ["m"],
                commitFlags: ["-c", "commit.gpgsign=false"], commitEnvironment: [:], occasion: .turnEnd)
        }
        #expect(same == .unchanged)

        // The agent commits by itself after the caller's operation began at `head`.
        try PlumbingGit.write("g.txt", "agent\n", in: fixture.app)
        try PlumbingGit.plain(["add", "g.txt"], in: fixture.app)
        try PlumbingGit.plain(["commit", "-q", "-m", "agent"], in: fixture.app)
        let moved = try PlumbingGit.plain(["rev-parse", "HEAD"], in: fixture.app)
        try PlumbingGit.write("f.txt", "app\n", in: fixture.app)
        try PlumbingGit.plain(["add", "f.txt"], in: fixture.app)
        do {
            _ = try await fixture.withTrust {
                try await HostGitPlumbingCommit.commit(
                    git: GitRunner(), workTree: fixture.app, expecting: .branch("main"), indexEnvironment: [:], paragraphs: ["m"],
                    commitFlags: ["-c", "commit.gpgsign=false"], commitEnvironment: [:], occasion: .turnEnd,
                    head: head)
            }
            Issue.record("expected the swap to fail")
        } catch GitError.commandFailed(let command, _, _) {
            // Round 6e (review B1): the swap is of the expected branch's own ref, never `HEAD`.
            #expect(command == "git update-ref refs/heads/main")
        }
        #expect(try PlumbingGit.plain(["rev-parse", "HEAD"], in: fixture.app) == moved)
    }

}

// MARK: - Fixture and plain git

/// Two repositories, `app` (the app's commit runs here) and `twin` (plain git), each with the same seed commit (fixed
/// identity and dates, so the same ids), under a canonical temporary folder.
struct PlumbingFixture: Sendable {
    static let dates = [
        "GIT_AUTHOR_DATE": "2026-01-01T00:00:00Z", "GIT_COMMITTER_DATE": "2026-01-01T00:00:00Z",
    ]
    let scratch: String
    let app: String
    let twin: String
    let trust = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])

    init(seeded: Bool = true) throws {
        TestProcessGuards.install()  // integration round 5a: the developer-free git settings (assigned item a)
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("h-6d-pc-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        scratch = PlumbingGit.canonical(raw)
        app = scratch + "/app"
        twin = scratch + "/twin"
        for repo in [app, twin] {
            try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
            try PlumbingGit.plain(["init", "-q", "-b", "main"], in: repo)
            try PlumbingGit.plain(["config", "user.name", "Plumbing Test"], in: repo)
            try PlumbingGit.plain(["config", "user.email", "test@nucleic.invalid"], in: repo)
            try PlumbingGit.plain(["config", "commit.gpgsign", "false"], in: repo)
            if seeded {
                try PlumbingGit.write("f.txt", "seed\n", in: repo)
                try PlumbingGit.plain(["add", "f.txt"], in: repo)
                try PlumbingGit.plain(["commit", "-q", "-m", "seed"], in: repo, env: Self.dates)
            }
        }
    }

    func withTrust<T: Sendable>(_ body: () async throws -> T) async rethrows -> T {
        try await HostGitTrust.$override.withValue(trust) { try await body() }
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: scratch)
    }
}

struct PlumbingGitFailure: Error, CustomStringConvertible {
    let description: String
}

/// Real git (and `ssh-keygen`), outside the app's runner: no system or global config, no injected `-c` pairs, no prompt,
/// no inherited `GIT_*` location.
enum PlumbingGit {
    static func canonical(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func write(_ relative: String, _ contents: String, in directory: String) throws {
        let url = URL(fileURLWithPath: directory + "/" + relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
    }

    /// Trimmed stdout; throws on a non-zero exit.
    @discardableResult
    static func plain(_ arguments: [String], in directory: String, env: [String: String] = [:]) throws -> String {
        let result = try run("git", arguments, in: directory, env: env)
        guard result.status == 0 else {
            throw PlumbingGitFailure(description: "git \(arguments.joined(separator: " ")): \(result.errors)")
        }
        return String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Raw stdout bytes; throws on a non-zero exit.
    static func plainRaw(_ arguments: [String], in directory: String) throws -> [UInt8] {
        let result = try run("git", arguments, in: directory, env: [:])
        guard result.status == 0 else {
            throw PlumbingGitFailure(description: "git \(arguments.joined(separator: " ")): \(result.errors)")
        }
        return result.output
    }

    /// The exit status, -1 when git could not be started.
    static func status(_ arguments: [String], in directory: String) -> Int32 {
        (try? run("git", arguments, in: directory, env: [:]))?.status ?? -1
    }

    static func keygen(_ arguments: [String]) -> Bool {
        (try? run("ssh-keygen", arguments, in: FileManager.default.temporaryDirectory.path, env: [:]))?.status == 0
    }

    private static func run(
        _ program: String, _ arguments: [String], in directory: String, env: [String: String]
    ) throws -> (status: Int32, output: [UInt8], errors: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [program] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("GIT_CONFIG_") || key.hasPrefix("GIT_DIR")
            || ["GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY"].contains(key) {
            environment.removeValue(forKey: key)
        }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        for (key, value) in env { environment[key] = value }
        process.environment = environment
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("h-6d-pc-out-\(UUID().uuidString)")
        let errors = FileManager.default.temporaryDirectory.appendingPathComponent("h-6d-pc-err-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        FileManager.default.createFile(atPath: errors.path, contents: nil)
        defer {
            try? FileManager.default.removeItem(at: output)
            try? FileManager.default.removeItem(at: errors)
        }
        let outputHandle = try FileHandle(forWritingTo: output)
        let errorHandle = try FileHandle(forWritingTo: errors)
        defer {
            try? outputHandle.close()
            try? errorHandle.close()
        }
        process.standardOutput = outputHandle
        process.standardError = errorHandle
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        let out = [UInt8](try Data(contentsOf: output))
        let err = String(decoding: try Data(contentsOf: errors), as: UTF8.self)
        return (process.terminationStatus, out, err)
    }
}
#endif
