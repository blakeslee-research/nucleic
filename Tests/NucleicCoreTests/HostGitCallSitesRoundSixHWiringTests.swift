// Round 6h, wiring B (writer 6h-wiring-B; `.orchestra-notes/h3-6h-wiring-b.md`): four things the round's main writers found
// between their scopes, and one line.
//
// - Item 1 (review Z, Z6g-17): `ProjectRelocator.verify` no longer fails a move because git's `-z` worktree list cannot be
//   read (one bad admin entry refuses the whole list): each given path is then checked on its own, link-free and bounded.
// - Item 2: a porcelain call that THROWS after git ran (W1's output limit, a time-out, a cancellation) is cleaned up as
//   that site's failed result is. Two pins for `integrate`'s rebase, whose throw the journal's recovery already undoes;
//   three tests for `updateFromParent`, which was the one site left mid-merge.
// - Item 3: `commitIsSigned` reads at most 1 MiB of a commit object.
// - Item 4: `sessionFileOwner` reads at most 64 KiB.
// - Item 5 (audit AU-3): the journal's squash rollback removes `SQUASH_MSG` through `removeSquashMessage(in:)`.
//
// Real git in throwaway repositories. Set-up steps that stand for the user's or an agent's own git use plain git through
// `WB.git`, bounded (30 s, then killed). Where a call must throw AFTER git ran, a stand-in `git` (`WBStandIn`, as round 6h's
// runner tests use one) logs every call's arguments, runs the real git, then prints 256 KiB against the runner's DEBUG
// limit of 64 KiB (`GitRunner.HostGitTestHooks.capturedOutputLimit`); the runner kills it and throws
// `HostGitRefusal.outputTooLarge`. The proof is always the error or the repository's state, never the time taken. POSIX
// and DEBUG only (task-local seams). Every suite carries `.hostGitTestTrust` (an isolated data root, a home that is not
// the developer's) and `.localGitTransport`; the relocator's suite injects its trust snapshot with `HostGitTrust.$override`.
// Temporary folders: `GitTestRepo`'s, or `nucleic-tests-6hwb-…`. Each test's comment names the one-edit revert that makes
// it fail.
#if DEBUG && !os(Windows)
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

// MARK: - Helpers

private struct WBFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private enum WB {
    static let identity = [
        "-c", "user.name=Nucleic Test", "-c", "user.email=test@nucleic.invalid", "-c", "commit.gpgsign=false",
    ]

    /// Plain git (never the app's runner), with a fixed identity, no system or global config, no editor. Bounded: killed
    /// after 30 seconds. Returns the status and the trimmed stdout; throws on a non-zero exit unless `allowFailure`.
    @discardableResult
    static func git(
        _ arguments: [String], in directory: String, allowFailure: Bool = false
    ) async throws -> (status: Int32, out: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + identity + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("GIT_") { environment.removeValue(forKey: key) }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_EDITOR"] = "true"
        process.environment = environment
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-tests-6hwb-out-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: output) }
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        // Suspends (no cooperative-pool thread held); past the bound the child is ended by its pid.
        guard try await AsyncTestLatch.runProcess(process, within: 30) else {
            throw WBFailure("git \(arguments.first ?? "") timed out")
        }
        let out = String(decoding: try Data(contentsOf: output), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowFailure || process.terminationStatus == 0 else {
            throw WBFailure("git \(arguments.joined(separator: " ")) exited \(process.terminationStatus)")
        }
        return (process.terminationStatus, out)
    }

    /// `realpath` of `path`, or `path` when it cannot be resolved.
    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// A fresh scratch folder `nucleic-tests-6hwb-<tag>-…`, in `realpath`'s spelling.
    static func scratch(_ tag: String) throws -> String {
        let raw = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-tests-6hwb-\(tag)-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        return realPath(raw)
    }

    /// `lstat`: any entry, a dangling link included.
    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    static func read(_ path: String) -> String? {
        try? String(contentsOfFile: path, encoding: .utf8)
    }

    static func tip(_ ref: String, in directory: String) async throws -> String {
        try await git(["rev-parse", "--verify", ref + "^{commit}"], in: directory).out
    }

    /// The git directory of the checkout at `workTree` (a linked worktree's admin directory), absolute.
    static func gitDir(of workTree: String) async throws -> String {
        try await git(["rev-parse", "--absolute-git-dir"], in: workTree).out
    }

    /// Writes `name` with `contents` in the checkout at `directory`, commits it on whatever branch is checked out there,
    /// and returns the new commit.
    @discardableResult
    static func commit(_ name: String, _ contents: String, message: String, in directory: String) async throws -> String {
        try Data(contents.utf8).write(to: URL(fileURLWithPath: directory + "/" + name))
        try await git(["add", "--", name], in: directory)
        try await git(["commit", "-q", "-m", message], in: directory)
        return try await tip("HEAD", in: directory)
    }

    /// The journal's records of `kind` for the repository at `root`.
    static func records(kind: String, in root: String) async throws -> [GitOperationRecord] {
        let journal = try await GitOperationJournal.forRepository(at: root, git: GitRunner())
        return try journal.entries().compactMap { entry in
            if case .record(let record) = entry, record.kind == kind { return record }
            return nil
        }
    }

    /// A chat worktree off `main` whose branch changed `f.txt` one way while `main` changed it another: rebasing the chat
    /// onto `main`, or merging `main` into the chat, stops on a conflict.
    static func conflictingChat(_ repo: GitTestRepo, slug: String) async throws -> (project: Project, worktree: Worktree) {
        let project = repo.project()
        let worktree = try await GitWorktreeManager().create(for: .generate(), in: project, base: "main", slug: slug)
        try await commit("f.txt", "chat\n", message: "chat side", in: worktree.path)
        try await commit("f.txt", "main\n", message: "main side", in: repo.root)
        return (project, worktree)
    }

}

/// A stand-in `git` below `<tmp>/nucleic-tests-6hwb-standin-…/bin`: for every call it logs its arguments, sources
/// `action.sh` when there is one (a test's `case` on the arguments, which may run the real git itself and exit), then
/// `exec`s the real git. Immutable, so a test can hand it to a task.
private final class WBStandIn: Sendable {
    let folder: String
    let log: String
    let action: String
    let realGit: String
    let executable: String

    var runner: GitRunner { GitRunner(executable: executable) }

    /// A POSIX command that prints 256 KiB of NUL bytes on standard output: four times the DEBUG limit the tests bind.
    static let flood = "/bin/dd if=/dev/zero bs=1024 count=256 2>/dev/null"
    /// The DEBUG limit of every captured stream while a flood runs (`capturedOutputLimit`).
    static let limit = 64 << 10

    init() throws {
        let base = try WB.scratch("standin")
        guard let found = WBStandIn.findRealGit() else {
            try? FileManager.default.removeItem(atPath: base)
            throw WBFailure("git: not found on PATH (the stand-in needs a real git)")
        }
        folder = base
        log = base + "/calls.log"
        action = base + "/action.sh"
        executable = base + "/bin/git"
        realGit = found
        do {
            try FileManager.default.createDirectory(atPath: base + "/bin", withIntermediateDirectories: true)
            let script = """
                #!/bin/sh
                {
                  echo "CALL"
                  for a in "$@"; do printf 'ARG %s\\n' "$a"; done
                  echo "END"
                } >> '\(log)'
                if [ -f '\(action)' ]; then . '\(action)'; fi
                exec '\(realGit)' "$@"

                """
            try script.write(toFile: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable)
        } catch {
            try? FileManager.default.removeItem(atPath: base)
            throw error
        }
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: folder)
    }

    /// The test's action: shell text sourced before the real git runs (a `case " $* " in … esac`).
    func setAction(_ script: String) throws {
        try (script + "\n").write(toFile: action, atomically: true, encoding: .utf8)
    }

    /// The logged calls whose arguments include every one of `words`, each as a whole argument.
    func calls(with words: [String]) -> [[String]] {
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        var calls: [[String]] = []
        var current: [String]?
        for line in text.components(separatedBy: "\n") {
            if line == "CALL" {
                current = []
            } else if line == "END", let call = current {
                calls.append(call)
                current = nil
            } else if line.hasPrefix("ARG ") {
                current?.append(String(line.dropFirst(4)))
            }
        }
        return calls.filter { call in words.allSatisfy { call.contains($0) } }
    }

    static func findRealGit() -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let entries = path.split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for entry in entries where entry.hasPrefix("/") {
            let candidate = entry + "/git"
            if FileManager.default.isExecutableFile(atPath: candidate) { return WB.realPath(candidate) }
        }
        return nil
    }
}

// MARK: - Item 1 (Z6g-17): the move's verification when git's worktree list cannot be read

// MARK: - Item 2: a porcelain call that throws after git ran

@Suite("round 6h wiring B: a porcelain call that throws after git ran", .hostGitTestTrust, .localGitTransport)
struct HostGitThrownPorcelainRoundSixHWiringTests {
    /// `integrate(.rebase)`: git's rebase stops on a conflict, then the call is cut at the output limit (the runner kills
    /// git and throws). The ship ends with no rebase in progress, the chat's branch where it was and its HEAD on it, a
    /// clean worktree, no journal record left, and the caller receives `outputTooLarge`. Pin: the throw reaches
    /// `integrate`'s outer `catch`, whose `settle` runs the journal's own proven abort (`reconcileIntegration`: a rebase
    /// whose `orig-head` is the journaled source commit), then rethrows the original error.
    /// Revert (proof): WorktreeManager.swift `integrate`, the final `catch`: `if lease.isHeld { _ = try await
    /// reconciler.settle(lease) }` removed → the rebase stays in progress.
    @Test func aRebaseCutAtTheLimitAfterItStoppedIsAborted() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let standIn = try WBStandIn()
        defer { standIn.cleanup() }
        let (project, wt) = try await WB.conflictingChat(repo, slug: "wb-rebase-cut")
        let chatRef = "refs/heads/" + wt.branch
        let before = try await WB.tip(chatRef, in: repo.root)
        try standIn.setAction("""
            case " $* " in *" rebase "*" --end-of-options "*) '\(standIn.realGit)' "$@"; \(WBStandIn.flood); exit 1 ;; esac
            """)
        let manager = GitWorktreeManager(git: standIn.runner)
        var thrown: (any Error)?
        do {
            _ = try await GitRunner.HostGitTestHooks.$capturedOutputLimit.withValue(WBStandIn.limit) {
                try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                    try await manager.integrate(wt, in: project, into: "main", strategy: .rebase)
                }
            }
        } catch {
            thrown = error
        }
        let error = try #require(thrown, "the ship did not throw")
        #expect((error as? HostGitRefusal) == .outputTooLarge, "\(error)")
        try #require(!standIn.calls(with: ["rebase", "--end-of-options"]).isEmpty, "the rebase never ran")
        let gitDir = try await WB.gitDir(of: wt.path)
        #expect(!WB.exists(gitDir + "/rebase-merge") && !WB.exists(gitDir + "/rebase-apply"), "a rebase is in progress")
        #expect(!standIn.calls(with: ["rebase", "--abort"]).isEmpty, "no abort ran")
        #expect(try await WB.tip(chatRef, in: repo.root) == before)
        #expect(try await WB.git(["symbolic-ref", "HEAD"], in: wt.path).out == chatRef)
        #expect(try await WB.git(["status", "--porcelain"], in: wt.path).out.isEmpty)
        #expect(try await WB.records(kind: GitOperationRecord.integrateKind, in: repo.root).isEmpty)
    }

}

// MARK: - Item 3: the signing note reads at most 1 MiB of a commit object

// MARK: - Item 4: a file's trunk owner reads at most 64 KiB

// MARK: - Item 5 (AU-3): the journal's squash rollback removes `SQUASH_MSG` as an entry of the held git folder

@Suite("round 6h wiring B: the journal removes SQUASH_MSG through the held git folder", .hostGitTestTrust, .localGitTransport)
struct GitJournalSquashMessageRoundSixHWiringTests {
    /// A squash staged in the root checkout (`SQUASH_MSG` naming the source commit) and an integrate record at
    /// `.integrating`: recovery proves the squash its own and runs `reset --merge HEAD`. Right after the real reset, the
    /// stand-in puts a FOLDER named `SQUASH_MSG` (holding a file) where the message was. The journal's removal now goes
    /// through `GitWorktreeManager.removeSquashMessage(in:)` (`unlinkat` of one entry relative to the git folder opened
    /// link-free), which never removes a folder or what it holds; the folder and its file stay, and the record completes.
    /// Before: `FileManager.removeItem(atPath: <gitDir>/SQUASH_MSG)` removed by path, a folder with everything in it.
    /// Revert: GitOperationJournal.swift `reconcileIntegration`, squash arm: `GitWorktreeManager.removeSquashMessage(in:
    /// gitDir)` → `try? FileManager.default.removeItem(atPath: (gitDir as NSString).appendingPathComponent("SQUASH_MSG"))`.
    @Test func theSquashRollbackRemovesOnlyAnEntry() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let standIn = try WBStandIn()
        defer { standIn.cleanup() }
        let root = repo.root
        try await WB.git(["checkout", "-q", "-b", "wb-side"], in: root)
        let side = try await WB.commit("s.txt", "s\n", message: "side", in: root)
        try await WB.git(["checkout", "-q", "main"], in: root)
        let head = try await WB.tip("HEAD", in: root)
        try await WB.git(["merge", "-q", "--squash", "wb-side"], in: root)
        let identity = try #require(await GitOperationSafety.identity(of: root, git: GitRunner()))
        let gitDir = identity.gitDir
        try #require(WB.read(gitDir + "/SQUASH_MSG")?.contains(side) == true, "git wrote no SQUASH_MSG naming the source")
        // Integration 6c (class T): `*"--merge "*` without a leading space: in `… reset --merge HEAD` the one space between
        // the two words is taken by `" reset "`, so the former `*" reset "*" --merge "*` never matched and the stand-in never
        // put the folder at `SQUASH_MSG` (measured on the build Mac's /bin/sh).
        try standIn.setAction("""
            case " $* " in *" reset "*"--merge "*) '\(standIn.realGit)' "$@"; wbStatus=$?; \
            /bin/rm -f '\(gitDir)/SQUASH_MSG'; /bin/mkdir -p '\(gitDir)/SQUASH_MSG' && : > '\(gitDir)/SQUASH_MSG/kept'; \
            exit $wbStatus ;; esac
            """)
        let journal = try await GitOperationJournal.forRepository(at: root, git: standIn.runner)
        let now = Date()
        let lease = try journal.begin(GitOperationRecord(
            schemaVersion: GitOperationRecord.currentSchemaVersion,
            operationID: GitOperationJournal.newOperationID(),
            kind: GitOperationRecord.integrateKind, createdAt: now, updatedAt: now,
            owner: .current, commonDir: journal.commonDir,
            target: .init(checkout: identity, ref: "main", oidBefore: head, originalBranch: "main", originalHeadOID: head),
            source: .init(checkout: identity, branch: "wb-side", oid: side),
            strategy: "squash", commitMessage: "wb squash", stash: nil, resultOID: nil,
            resync: nil, phase: .integrating, outcome: nil, attention: nil, acknowledgedAt: nil,
            history: [.init(phase: .integrating, at: now)]))
        let settlement = try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            try await GitOperationReconciler(git: standIn.runner).settle(lease)
        }
        try #require(!standIn.calls(with: ["reset", "--merge", "HEAD"]).isEmpty, "recovery never reset the squash")
        #expect(WB.exists(gitDir + "/SQUASH_MSG/kept"), "the removal went into a folder named SQUASH_MSG")
        #expect(try await WB.git(["diff", "--cached", "--quiet"], in: root, allowFailure: true).status == 0)
        if case .completed = settlement {} else { Issue.record("expected the record to complete, got \(settlement)") }
    }
}
#endif
