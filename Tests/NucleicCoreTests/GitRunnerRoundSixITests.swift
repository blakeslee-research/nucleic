// Round 6i (writer 6i-W1; `.orchestra-notes/h3-6i-w1.md`, plan section 6 "6i-W1" (e)): the runner's capture limits, the
// drain of a write past its limit, the bytes of `runBytes`, the removal walk's single listing of its top and its pass
// bound, and the staging folder's spelling check.
// - X6h-3 / H3-D178: the default limit is 64 MiB; `checked` and the spliced call take `outputLimit`, the spliced call
//   bounds its running total.
// - X6h-4 / H3-D178 (the owner's decision of 2026-11-24): a call that is not a read and passes its limit runs to its end,
//   its after-call steps see the real status, then it throws `outputTooLarge`; a read is still killed.
// - X-(f) / H3-D176: `runBytes` returns standard output's bytes unchanged.
// - X6h-2, X-T2: the walk lists its top once; the pass bound stops it.
// - SP-S16 / H3-D187: the staging, index-copy and journal folder checks ask every spelling.
// Every test has its own scratch folder `nucleic-tests-6i1-<8 hex>` below `NSTemporaryDirectory()` (removed in `defer`),
// its own data root (`NucleicPaths.$testDataRoot`) and trust snapshot (`HostGitTrust.$override`); nothing touches the real
// home, data root or control base. A recording stand-in `git` answers `git version`, logs its arguments, sources an
// optional action, then runs the real git. Floods are bounded (at most 1 MiB) against a DEBUG limit of 64 KiB. Proof by
// value (an error, a marker file, a log line, a count), never by elapsed time. POSIX and DEBUG only.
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

@Suite("Round 6i (6i-W1): the runner's limits and drain, runBytes, the removal walk", .serialized)
struct GitRunnerRoundSixITests {
    init() {
        TestProcessGuards.install()
    }

    // MARK: X6h-3, the limits

    /// The default limit of a captured stream is 64 MiB (package parity); a read without the profile keeps at most 8 MiB.
    /// Revert (proof, row i-default): GitRunner.swift `defaultOutputLimit = 64 << 20` → `256 << 20`.
    @Test func theDefaultLimitIs64MiB() {
        #expect(NucleicCore.GitRunner.defaultOutputLimit == 64 << 20)
        #expect(NucleicCore.GitRunner.readOutputLimit == 8 << 20)
    }

    /// Three batches of a spliced `ls-files` (7,600 pathspecs: more than two batches' worth), each printing 40 KiB, with an
    /// `outputLimit` of 100 KiB: the third batch finds only 20 KiB of room and the call throws `outputTooLarge`. No DEBUG
    /// limit (the caller's own).
    /// Revert (proof, row i-splice): GitRunner.swift `runSpliced`, `outputLimit: room` → `outputLimit: total` (each batch
    /// gets the full limit again): the call answers 120 KiB.
    @Test(.timeLimit(.minutes(2))) func aSplicedCallIsBoundedInTotal() async throws {
        let f = try I6Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        try f.setAction("ls-files", "\(I6Fixture.flood(kib: 40)); exit 0")
        let items = (0..<7_600).map { "p\($0)" }
        #expect(NucleicCore.GitRunner.batches(items, leading: 2).count == 3, "the test needs three batches")
        let trust = f.trust(recorded: [f.common])
        do {
            let result = try await f.scope(trust: trust) {
                try await f.runner.runSpliced(["ls-files", "--"], items, in: f.repo, outputLimit: 100 << 10)
            }
            Issue.record("the spliced call answered \(result.stdout.utf8.count) bytes")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .outputTooLarge)
        }
    }

    /// `checked` passes its `outputLimit`: a profiled `log` whose stand-in prints 2 KiB, with a limit of 1 KiB, throws.
    /// Revert (proof, row i-checked): GitRunner.swift `checked`, `outputLimit: outputLimit` dropped from its `run` call:
    /// the 2 KiB come back.
    @Test(.timeLimit(.minutes(1))) func checkedTakesALimit() async throws {
        let f = try I6Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        try f.setAction("log", "\(I6Fixture.flood(kib: 2)); exit 0")
        let trust = f.trust(recorded: [f.common])
        do {
            let answer = try await f.scope(trust: trust) {
                try await f.runner.checked(["log", "-1", "--format=%H"], in: f.repo, outputLimit: 1 << 10)
            }
            Issue.record("checked answered \(answer.utf8.count) bytes")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .outputTooLarge)
        }
    }

    // MARK: X6h-4, the drain

    /// A config-writing write (`remote add`, journaled, class not read) whose stand-in prints 1 MiB (DEBUG limit 64 KiB),
    /// then writes a marker and runs the real git: the call throws `outputTooLarge`, AND the marker exists (git was not
    /// killed), AND the after-call steps saw status 0 (LOG18 `hostgit.profile.after … replay=ok`: the replay runs only
    /// after success), AND `<C>/config` holds the new remote.
    /// Revert (proof, row i-drain): GitRunner.swift `drainsPastLimit`, its body → `return false`: the group is killed in
    /// the flood (1 MiB is far more than a pipe holds, so the writer is blocked when it is), the marker is absent and
    /// LOG18 says `replay=none`.
    @Test(.timeLimit(.minutes(2))) func aWriteThatPrintsTooMuchRunsToItsEnd() async throws {
        let f = try I6Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let marker = f.scratch + "/write-ran-to-its-end"
        try f.setAction("remote", "\(I6Fixture.flood(kib: 1024)); : > '\(marker)'")
        let trust = f.trust(recorded: [f.common])
        let capture = HostGitLogCapture()
        do {
            let result = try await NucleicCore.GitRunner.HostGitTestHooks.$capturedOutputLimit.withValue(64 << 10) {
                try await f.scope(trust: trust, capture: capture) {
                    try await f.runner.run(["remote", "add", "origin", "https://example.invalid/r.git"], in: f.repo)
                }
            }
            Issue.record("the write answered status \(result.status)")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .outputTooLarge)
        }
        #expect(FileManager.default.fileExists(atPath: marker), "the write was killed at its limit")
        let after = capture.lines.map(\.line).filter { $0.hasPrefix("hostgit.profile.after ") }
        #expect(after.contains { $0.contains("replay=ok") }, "\(after)")
        #expect(try f.plain(["config", "remote.origin.url"], in: f.repo) == "https://example.invalid/r.git")
        #expect(capture.lines.contains { $0.line.contains("reason=output-too-large") })
    }

    /// A read (`log`, profiled) whose stand-in prints 1 MiB, then writes a marker: refused, and the marker is absent once
    /// the call returned (the call waits for its child; a child that lived past the flood would have written it first).
    /// Pin of reads (H3-D178: reads are still killed).
    @Test(.timeLimit(.minutes(1))) func aReadThatPrintsTooMuchIsStillKilled() async throws {
        let f = try I6Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let marker = f.scratch + "/read-lived-past-the-flood"
        try f.setAction("log", "\(I6Fixture.flood(kib: 1024)); sleep 20; : > '\(marker)'; exit 0")
        let trust = f.trust(recorded: [f.common])
        do {
            let result = try await NucleicCore.GitRunner.HostGitTestHooks.$capturedOutputLimit.withValue(64 << 10) {
                try await f.scope(trust: trust) {
                    try await f.runner.run(["log", "-1", "--format=%H"], in: f.repo)
                }
            }
            Issue.record("the read answered \(result.stdout.utf8.count) bytes")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .outputTooLarge)
        }
        #expect(!FileManager.default.fileExists(atPath: marker), "the read was not killed")
    }

    // MARK: X-(f), the bytes

    /// A stand-in `show` that prints the bytes 0xFF 0x00 0x80 0x0A: `runBytes` returns exactly them; `run` decodes them
    /// (U+FFFD for the two bytes that are not UTF-8).
    /// Revert (proof, row i-bytes): GitRunner.swift `runBytes`, its body → `let result = try await run(args, in: cwd, env:
    /// env, timeout: timeout, outputLimit: outputLimit); return GitBytesResult(status: result.status, stdout:
    /// Data(result.stdout.utf8), stderr: result.stderr)`: the bytes come back as EF BF BD 00 EF BF BD 0A.
    @Test(.timeLimit(.minutes(1))) func runBytesKeepsEveryByte() async throws {
        let f = try I6Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        try f.setAction("show", "printf '\\377\\000\\200\\n'; exit 0")
        let trust = f.trust(recorded: [f.common])
        let bytes = try await f.scope(trust: trust) { try await f.runner.runBytes(["show", "HEAD"], in: f.repo) }
        #expect(bytes.ok, "\(bytes.stderr)")
        #expect(bytes.stdout == Data([0xFF, 0x00, 0x80, 0x0A]), "\(Array(bytes.stdout))")
        let text = try await f.scope(trust: trust) { try await f.runner.run(["show", "HEAD"], in: f.repo) }
        #expect(text.stdout.unicodeScalars.contains("\u{FFFD}"))
    }

    // MARK: X6h-2 and X-T2, the removal walk

    /// The top holds 2,000 folders of mode 0000 (each removal fails `EACCES`) and one chain 800 folders deep with a file at
    /// each level (folded up into the top 16 levels at a time, so about 50 passes). The walk reads at most 2,001 names of
    /// the top (once) plus the chain's own 1,600 and a margin of 64 (DEBUG `testEntriesRead`); it throws `EACCES` and the
    /// chain is gone. As the superuser the mode stops nothing (known issue, intermittent: the count then holds anyway).
    /// Revert (proof, row i-walkonce): HostGitDescriptorFiles.swift `DescriptorCalls.emptyTop`, `pending = walk.moved` →
    /// `pending = walk.moved.isEmpty ? [] : try entries(of: top)` (a pass after a move lists the whole top again, round
    /// 6h's rule): about 50 × 2,001 names.
    @Test(.timeLimit(.minutes(3))) func theWalkReadsTheTopOnce() throws {
        if geteuid() == 0 {
            withKnownIssue("root removes from a mode 0000 folder", isIntermittent: true) { try walkReadsTheTopOnce() }
        } else {
            try walkReadsTheTopOnce()
        }
    }

    private func walkReadsTheTopOnce() throws {
        let f = try I6Fixture()
        defer { f.cleanup() }
        let base = f.scratch + "/removal"
        let tree = base + "/tree"
        try FileManager.default.createDirectory(atPath: tree, withIntermediateDirectories: true)
        let locked = (0..<2_000).map { "locked-\($0)" }
        for name in locked {
            try FileManager.default.createDirectory(atPath: tree + "/" + name, withIntermediateDirectories: false)
            #expect(chmod(tree + "/" + name, 0o000) == 0)
        }
        defer { for name in locked { _ = chmod(tree + "/" + name, 0o700) } }
        try I6Fixture.makeChain(in: tree, top: "deep", levels: 800)
        let expected = try #require(I6Fixture.identity(tree))
        let directory = try HostGitDescriptorFiles.openDirectory(base, expected: nil)
        defer { HostGitDescriptorFiles.close(directory) }
        let read = HostGitHeldPeak()
        var code: Int32?
        do {
            _ = try HostGitDescriptorFiles.$testEntriesRead.withValue(read) {
                try HostGitDescriptorFiles.removeTree(named: "tree", in: directory, expected: expected)
            }
        } catch let failure as SessionFileOpen.Failure {
            code = failure.code
        }
        #expect(code == EACCES, "\(String(describing: code))")
        #expect(read.peak <= 2_001 + 2 * 800 + 64, "the walk read \(read.peak) names")
        #expect(read.peak >= 2_001, "the counter saw only \(read.peak): the walk was not counted")
        #expect(!I6Fixture.exists(tree + "/deep"), "the chain was left")
    }

    /// A chain 80 folders deep (five passes' worth) with the DEBUG pass bound at 3: the walk throws `EBUSY` and counts 3
    /// passes (DEBUG `testPasses`).
    /// Revert (proof, row i-passes): HostGitDescriptorFiles.swift `DescriptorCalls.emptyTop`, the line `guard passes <=
    /// bound else { … }` removed: the chain is removed and nothing is thrown.
    @Test(.timeLimit(.minutes(1))) func aPassBoundStopsTheWalk() throws {
        let f = try I6Fixture()
        defer { f.cleanup() }
        let base = f.scratch + "/removal"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        try I6Fixture.makeChain(in: base, top: "deep", levels: 80)
        let expected = try #require(I6Fixture.identity(base + "/deep"))
        let directory = try HostGitDescriptorFiles.openDirectory(base, expected: nil)
        defer { HostGitDescriptorFiles.close(directory) }
        let passes = HostGitHeldPeak()
        var code: Int32?
        do {
            _ = try HostGitDescriptorFiles.$testMaxPasses.withValue(3) {
                try HostGitDescriptorFiles.$testPasses.withValue(passes) {
                    try HostGitDescriptorFiles.removeTree(named: "deep", in: directory, expected: expected)
                }
            }
        } catch let failure as SessionFileOpen.Failure {
            code = failure.code
        }
        #expect(code == EBUSY, "\(String(describing: code))")
        #expect(passes.peak == 3, "\(passes.peak) passes")
    }

    // MARK: SP-S16, the folder checks' spellings

    /// The agent-writable root is `<scratch>/alias`, a link to `<scratch>/real`; the data root is given as
    /// `<scratch>/alias/data`, whose `realpath` is `<scratch>/real/data` (outside every root by bytes). The staging folder's
    /// check refuses it (inside); the stash and merge gates' check of `GIT_INDEX_FILE` finds no checked copy; the
    /// write-back journal's launch recovery skips it (`reason=data-root`). A data root outside the root passes all three.
    /// Revert (proof, row i-staging-spell): GitRunner.swift `HostGitSetupStaging.isInsideRoot`, its body → `guard let
    /// resolved = path(dataRoot: dataRoot) else { return true }; return trust.isInsideAgentWritableRoot(resolved)` (round
    /// 6h's `realpath`-only question): the first expectation fails. Rows i-index-spell (GitRunner.swift `checkedIndexCopy`,
    /// the two `AgentWritableFolders.contains` lines → `!trust.isInsideAgentWritableRoot(folder)`) and i-journal-spell
    /// (HostGitIndexGuard.swift `HostGitIndexWriteBack.recover`, the guard → round 6h's three `canonicalPath`
    /// questions) fail the second and the third.
    @Test func theStagingFolderCheckAsksEverySpelling() throws {
        let f = try I6Fixture()
        defer { f.cleanup() }
        let real = f.scratch + "/real"
        let alias = f.scratch + "/alias"
        for folder in [real + "/data/host-git/index", real + "/data/host-git/index-journal", f.scratch + "/outside/data"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: real)
        let trust = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [alias], exemptCommonDirectories: [])
        let exposed = URL(fileURLWithPath: alias + "/data", isDirectory: true)
        let outside = URL(fileURLWithPath: f.scratch + "/outside/data", isDirectory: true)

        #expect(NucleicCore.GitRunner.HostGitTestHooks.stagingRootIsRefusedInside(trust: trust, dataRoot: exposed))
        #expect(!NucleicCore.GitRunner.HostGitTestHooks.stagingRootIsRefusedInside(trust: trust, dataRoot: outside))

        let copy = real + "/data/host-git/index/copy-1"
        #expect(NucleicCore.GitRunner.HostGitTestHooks.checkedIndexCopy(
            indexFile: copy, trust: trust, dataRoot: exposed) == nil)

        let capture = HostGitLogCapture()
        _ = HostGitNotices.$testCapture.withValue(capture) {
            HostGitIndexWriteBack.recover(dataRoot: exposed, trust: trust, now: Date())
        }
        #expect(capture.lines.contains { $0.line.hasSuffix("outcome=skipped reason=data-root") }, "\(capture.lines)")
    }
}

// MARK: - Fixture

/// A throwaway agent root, a data root, and a stand-in `git` that answers `git version`, logs its arguments, sources an
/// optional action, then runs the real git. Below `<tmp>/nucleic-tests-6i1-<8 hex>`. Immutable, so a test can hand it to a
/// task.
private final class I6Fixture: Sendable {
    let scratch: String
    let agent: String
    let dataRoot: URL
    let bin: String
    let action: String
    let realGit: String
    let repo: String

    var common: String { repo + "/.git" }
    var runner: NucleicCore.GitRunner { NucleicCore.GitRunner(executable: bin + "/git") }

    init() throws {
        TestProcessGuards.install()
        let tag = String(UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(8))
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6i1-\(tag)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = I6Fixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        action = scratch + "/action.sh"
        repo = agent + "/repo"
        for folder in [agent, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = I6Fixture.findRealGit() else {
            try? FileManager.default.removeItem(atPath: scratch)
            throw NucleicCore.GitError.spawnFailed("git: not found on PATH (the stand-in needs a real git)")
        }
        realGit = found
        let script = """
            #!/bin/sh
            if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then echo "git version 2.56.1"; exit 0; fi
            if [ -f '\(action)' ]; then . '\(action)'; fi
            exec '\(realGit)' "$@"

            """
        try script.write(toFile: bin + "/git", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/git")
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    func trust(recorded: [String] = []) -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: Set(recorded), agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    func scope<T: Sendable>(
        trust: HostGitTrustSnapshot? = nil, capture: HostGitLogCapture? = nil, _ body: () async throws -> T
    ) async throws -> T {
        try await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
            try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
                try await HostGitTrust.$override.withValue(trust ?? self.trust()) {
                    try await HostGitNotices.$testCapture.withValue(capture ?? HostGitLogCapture()) {
                        try await body()
                    }
                }
            }
        }
    }

    /// `case " $* " in *" <word> "*) <script> ;; esac` as the stand-in's action, before the real git.
    func setAction(_ word: String, _ script: String) throws {
        try "case \" $* \" in *\" \(word) \"*) \(script) ;; esac\n".write(toFile: action, atomically: true, encoding: .utf8)
    }

    /// A POSIX command printing `kib` KiB of NUL bytes on standard output.
    static func flood(kib: Int) -> String {
        "dd if=/dev/zero bs=1024 count=\(kib) 2>/dev/null"
    }

    /// `repo` inside the agent root, with one commit on `main` (plain git).
    func makeRepository() throws {
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"], in: repo)
        try plain(["config", "user.name", "Runner Test"], in: repo)
        try plain(["config", "user.email", "runner@test.invalid"], in: repo)
        try plain(["config", "commit.gpgsign", "false"], in: repo)
        try "# repo\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        try plain(["add", "README.md"], in: repo)
        try plain(["commit", "-q", "-m", "initial"], in: repo)
    }

    /// Plain git (never the runner), its trimmed standard output; throws on a non-zero exit. Bounded: 60 s, then killed.
    @discardableResult
    func plain(_ args: [String], in cwd: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: realGit)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let box = I6ProcessBox(process)
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { box.terminateIfRunning() }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NucleicCore.GitError.commandFailed(
                command: "git " + (args.first ?? ""), status: process.terminationStatus, stderr: "")
        }
        return String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A chain `top/d/d/…` of `levels` folders below `base`, a file `f` in each, made through descriptors.
    static func makeChain(in base: String, top: String, levels: Int) throws {
        func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var current = open(base, O_RDONLY | O_DIRECTORY)
        guard current >= 0 else { throw failure() }
        defer { _ = close(current) }
        var name = top
        for _ in 0..<levels {
            guard mkdirat(current, name, 0o755) == 0 else { throw failure() }
            let next = openat(current, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard next >= 0 else { throw failure() }
            _ = close(current)
            current = next
            let file = openat(current, "f", O_WRONLY | O_CREAT | O_EXCL, mode_t(0o644))
            guard file >= 0 else { throw failure() }
            _ = close(file)
            name = "d"
        }
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    static func identity(_ path: String) -> SessionFileOpen.Identity? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return SessionFileOpen.Identity(info)
    }

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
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
}

/// The child, for the watchdog's queue block.
private final class I6ProcessBox: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) { self.process = process }

    func terminateIfRunning() {
        if process.isRunning { process.terminate() }
    }
}
#endif
