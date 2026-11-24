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

    /// The commit object (author, committer, the one parent, the tree, the message bytes) and the reflog lines are those
    /// porcelain `commit -m … -m …` recorded in a twin repository holding the same change, with the same dates: the same
    /// object id. Protects `committedMessage`, `reflogMessage`, `commit`'s parent and swap. It fails on code where the
    /// message is passed raw (trailing blanks kept) or the reflog text differs.
    @Test(arguments: Self.messages)
    func commitObjectIsWhatPorcelainRecorded(paragraphs: [String]) async throws {
        let fixture = try PlumbingFixture()
        defer { fixture.remove() }
        for repo in [fixture.app, fixture.twin] {
            try PlumbingGit.write("f.txt", "changed\n", in: repo)
            try PlumbingGit.plain(["add", "f.txt"], in: repo, env: PlumbingFixture.dates)
        }
        // Integration round 5a (class F): porcelain gets the message as the file `commit -m p1 -m p2 …` builds in memory
        // (git's `opt_parse_m`: a newline between paragraphs, each completed with a newline; the same cleanup for `-F`
        // and `-m` without an editor). Foundation's `Process` hands its arguments to the child in decomposed form
        // (measured on macOS: `-m "café"` reached git as `cafe` + U+0301), while the app's runner passes the bytes as
        // given, so a non-ASCII `-m` made the twin's message differ from the one the app was asked to commit.
        var porcelainMessage = ""
        for paragraph in paragraphs {
            if !porcelainMessage.isEmpty { porcelainMessage += "\n" }
            porcelainMessage += paragraph
            if !porcelainMessage.hasSuffix("\n") { porcelainMessage += "\n" }
        }
        let messageFile = fixture.scratch + "/twin-message"
        try Data(porcelainMessage.utf8).write(to: URL(fileURLWithPath: messageFile))
        try PlumbingGit.plain(["commit", "-q", "-F", messageFile], in: fixture.twin, env: PlumbingFixture.dates)
        let outcome = try await fixture.withTrust {
            try await HostGitPlumbingCommit.commit(
                git: GitRunner(), workTree: fixture.app, expecting: .branch("main"), indexEnvironment: [:], paragraphs: paragraphs,
                commitFlags: ["-c", "commit.gpgsign=false"], commitEnvironment: PlumbingFixture.dates,
                occasion: .turnEnd)
        }
        let appHead = try PlumbingGit.plain(["rev-parse", "HEAD"], in: fixture.app)
        #expect(outcome == .committed(appHead))
        #expect(appHead == (try PlumbingGit.plain(["rev-parse", "HEAD"], in: fixture.twin)))
        #expect(try PlumbingGit.plainRaw(["cat-file", "commit", "HEAD"], in: fixture.app)
            == PlumbingGit.plainRaw(["cat-file", "commit", "HEAD"], in: fixture.twin))
        for ref in ["HEAD", "main"] {
            #expect(try PlumbingGit.plain(["reflog", "-1", "--format=%gs", ref], in: fixture.app)
                == PlumbingGit.plain(["reflog", "-1", "--format=%gs", ref], in: fixture.twin))
        }
    }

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

    /// A commit signed with the managed key (`commitConfig` with a `.managed` config holding a key generated here, never
    /// printed) verifies with plain git and an allowed-signers file naming that key; with signing off the commit has no
    /// `gpgsig` header. Protects `signingArguments` (H1-4: `commit-tree` ignores `commit.gpgSign`, so without an explicit
    /// `-S` every managed-key commit would be unsigned). The runner's `signingDecision(commitArguments:in:env:)` answers
    /// `.signed(key:)` for the caller's own `-c user.signingkey` and `commit.gpgsign=true` (the managed key's flags), so
    /// `commit-tree` gets `-S<key>`; with `-c commit.gpgsign=false` it answers `.unsigned` and no flag is passed. Skips
    /// where `ssh-keygen` cannot make a key.
    @Test func managedKeyCommitVerifiesAndUnsignedHasNoSignature() async throws {
        let fixture = try PlumbingFixture()
        defer { fixture.remove() }
        let keys = fixture.scratch + "/keys"
        try FileManager.default.createDirectory(atPath: keys, withIntermediateDirectories: true)
        chmod(keys, 0o700)
        guard PlumbingGit.keygen(["-q", "-t", "ed25519", "-N", "", "-C", "nucleic-test", "-f", keys + "/key"]) else {
            return  // the host cannot make a key: skip
        }
        let privateKey = try String(contentsOfFile: keys + "/key", encoding: .utf8)
        let publicKey = try String(contentsOfFile: keys + "/key.pub", encoding: .utf8)
        let fields = publicKey.split(separator: " ")
        guard fields.count >= 2 else { return }
        try Data("nucleic-test \(fields[0]) \(fields[1])\n".utf8)
            .write(to: URL(fileURLWithPath: keys + "/allowed"))

        try PlumbingGit.write("f.txt", "signed\n", in: fixture.app)
        try PlumbingGit.plain(["add", "f.txt"], in: fixture.app)
        let config = GitHubCredentialConfig(mode: .managed, sshPrivateKey: privateKey)
        let (flags, env, cleanup) = GitHubCredentialProvisioner.commitConfig(config, unsignedFallback: .forceOff)
        defer { cleanup() }
        let signed = try await fixture.withTrust {
            try await HostGitPlumbingCommit.commit(
                git: GitRunner(), workTree: fixture.app, expecting: .branch("main"), indexEnvironment: [:], paragraphs: ["signed"],
                commitFlags: flags, commitEnvironment: env, occasion: .turnEnd)
        }
        guard case .committed(let id) = signed else {
            Issue.record("expected a signed commit, got \(signed)")
            return
        }
        #expect(try PlumbingGit.hasSignature(id, in: fixture.app))
        #expect(PlumbingGit.status(
            ["-c", "gpg.ssh.allowedSignersFile=" + keys + "/allowed", "verify-commit", id], in: fixture.app) == 0)

        try PlumbingGit.write("f.txt", "unsigned\n", in: fixture.app)
        try PlumbingGit.plain(["add", "f.txt"], in: fixture.app)
        let unsigned = try await fixture.withTrust {
            try await HostGitPlumbingCommit.commit(
                git: GitRunner(), workTree: fixture.app, expecting: .branch("main"), indexEnvironment: [:], paragraphs: ["unsigned"],
                commitFlags: ["-c", "commit.gpgsign=false"], commitEnvironment: [:], occasion: .turnEnd)
        }
        guard case .committed(let plainID) = unsigned else {
            Issue.record("expected an unsigned commit, got \(unsigned)")
            return
        }
        #expect(try !PlumbingGit.hasSignature(plainID, in: fixture.app))
    }

    /// The first commit of a branch: no parent, the reflog `commit (initial): <subject>`, the same object as porcelain's.
    /// Protects `resolveHead`'s unborn branch, the empty old value of the swap and `reflogMessage(initial:)`.
    @Test func firstCommitOfABranchIsPorcelainsInitialCommit() async throws {
        let fixture = try PlumbingFixture(seeded: false)
        defer { fixture.remove() }
        for repo in [fixture.app, fixture.twin] {
            try PlumbingGit.write("f.txt", "first\n", in: repo)
            try PlumbingGit.plain(["add", "f.txt"], in: repo)
        }
        try PlumbingGit.plain(["commit", "-q", "-m", "first"], in: fixture.twin, env: PlumbingFixture.dates)
        let outcome = try await fixture.withTrust {
            try await HostGitPlumbingCommit.commit(
                git: GitRunner(), workTree: fixture.app, expecting: .branch("main"), indexEnvironment: [:], paragraphs: ["first"],
                commitFlags: ["-c", "commit.gpgsign=false"], commitEnvironment: PlumbingFixture.dates,
                occasion: .turnEnd)
        }
        #expect(outcome == .committed(try PlumbingGit.plain(["rev-parse", "HEAD"], in: fixture.twin)))
        #expect(try PlumbingGit.plain(["reflog", "-1", "--format=%gs", "main"], in: fixture.app) == "commit (initial): first")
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

    /// Delta review 8 F1, item 2: an abort the runner refuses because the git directory holds an autostash becomes
    /// `HostGitAutostashKept` (text M16b), the merge is left (`MERGE_HEAD` stays) and the stash is not applied. Needs W1's
    /// autostash gate in the runner (round 6d); without it git aborts and applies the planted stash.
    @Test func anAbortThatMeetsAnAutostashKeepsTheMerge() async throws {
        let fixture = try PlumbingFixture()
        defer { fixture.remove() }
        let repo = fixture.app
        // A stash-shaped commit that would write `planted.txt` (made first, then the file is gone again).
        try PlumbingGit.write("planted.txt", "planted\n", in: repo)
        try PlumbingGit.plain(["add", "planted.txt"], in: repo)
        let stash = try PlumbingGit.plain(["stash", "create"], in: repo)
        try PlumbingGit.plain(["rm", "-q", "--cached", "planted.txt"], in: repo)
        try FileManager.default.removeItem(atPath: repo + "/planted.txt")
        // A real conflicted merge, made with plain git (the user's or agent's own).
        try PlumbingGit.plain(["checkout", "-q", "-b", "side"], in: repo)
        try PlumbingGit.write("f.txt", "side\n", in: repo)
        try PlumbingGit.plain(["commit", "-q", "-am", "side"], in: repo)
        try PlumbingGit.plain(["checkout", "-q", "main"], in: repo)
        try PlumbingGit.write("f.txt", "main\n", in: repo)
        try PlumbingGit.plain(["commit", "-q", "-am", "main"], in: repo)
        #expect(PlumbingGit.status(["merge", "side"], in: repo) == 1)
        // The stash named as the merge's autostash, as an agent can plant it.
        try Data((stash + "\n").utf8).write(to: URL(fileURLWithPath: repo + "/.git/MERGE_AUTOSTASH"))
        do {
            _ = try await fixture.withTrust {
                try await HostGitPlumbingCommit.abort(git: GitRunner(), ["merge", "--abort"], in: repo)
            }
            Issue.record("expected the abort to be refused")
        } catch let kept as HostGitAutostashKept {
            #expect(kept.verb == "merge")
            // Round 6e (review B5): M16b names the worktree's folder (its last component only); the journal's reason
            // keeps the folder-free text.
            #expect(kept.description == HostGitRecoveryTexts.autostashKept(
                subject: HostGitRefusal.thisRepository, folder: HostGitRefusal.folderName(of: repo)))
            #expect(kept.recoveryReason == HostGitRecoveryTexts.autostashKept(subject: HostGitRefusal.thisRepository))
        }
        #expect(FileManager.default.fileExists(atPath: repo + "/.git/MERGE_HEAD"))
        #expect(!FileManager.default.fileExists(atPath: repo + "/planted.txt"))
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

    /// Whether the commit `id` carries a `gpgsig` header.
    static func hasSignature(_ id: String, in directory: String) throws -> Bool {
        let object = String(decoding: try plainRaw(["cat-file", "commit", id], in: directory), as: UTF8.self)
        for line in object.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.isEmpty { break }
            if line.hasPrefix("gpgsig ") { return true }
        }
        return false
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
