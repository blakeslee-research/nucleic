// Round 6j (writer 6j-W1; `.orchestra-notes/h3-6j-w1.md`, plan section 4 "6j-W1" (g)): the runner's drain and its seams.
// - X6i-2 / H3-D210: a discarding streaming drain observes the abort at once (`StreamingAbortSignal.hasFired`).
// - X6i-3: the drain of a write past its limit, proved on the legs round 6i proved none of: the stderr leg of `run`,
//   `runRedirected` (stderr), `runStreamingInput` (stdout) and the set-up target (`clone`).
// - X6i-4 / SP-S16: the checked index copies' folder and the write-back journal's folder ask every spelling.
// - The supervisor's addenda: P5 (`HostGitTestHooks.spawnedArguments`) and P6 (`capturedOutputLimitSparesProbes`).
// Every test has its own scratch folder `nucleic-tests-6j1-<8 hex>` below `NSTemporaryDirectory()` (removed in `defer`),
// its own data root (`NucleicPaths.$testDataRoot`) and trust snapshot (`HostGitTrust.$override`); nothing touches the real
// home, data root or control base. A stand-in `git` answers `git version`, sources an optional action, then runs the real
// git. Floods are at most 1 MiB against a DEBUG limit of 64 KiB (the files of the size tests are sparse). Proof by value
// (an error, a marker file, a file offset, a list of arguments), never by elapsed time or a ratio. Each test names the
// one-edit revert that makes it fail. POSIX and DEBUG only.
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

@Suite("Round 6j (6j-W1): the runner's drain legs and seams", .serialized)
struct GitRunnerRoundSixJTests {
    init() {
        TestProcessGuards.install()
    }

    // MARK: X6i-2, the abort of a discarding drain

    /// The streaming drain's loop in discard mode over a 32 MiB sparse FILE (a source that never answers `EAGAIN`, so the
    /// loop never reaches its `poll(2)` and the abort could only be seen by looking at it): with the abort already fired it
    /// stops within a chunk or two of its 4 KiB limit (the file offset stays below 1 MiB) and keeps nothing; with no abort
    /// it reads to the end (offset = 32 MiB: the drain of X6h-4 is intact).
    /// Revert (proof, row j-drain-abort): GitRunner.swift `readToEndOrAbort`, the line `if abort.hasFired { break }` in the
    /// `if discarding { … }` block removed: the first row reads all 32 MiB.
    @Test(.timeLimit(.minutes(1))) func aDiscardingDrainStopsOnceTheAbortHasFired() throws {
        let f = try J1Fixture()
        defer { f.cleanup() }
        let path = f.scratch + "/sparse"
        FileManager.default.createFile(atPath: path, contents: nil)
        let length = off_t(32 << 20)
        try #require(truncate(path, length) == 0)

        func offsetAfterDrain(abortFired: Bool) throws -> (offset: off_t, kept: Int) {
            let descriptor = open(path, O_RDONLY)
            try #require(descriptor >= 0)
            defer { _ = close(descriptor) }
            let kept = NucleicCore.GitRunner.HostGitTestHooks.discardingDrain(
                descriptor, limit: 4 << 10, abortFired: abortFired)
            return (lseek(descriptor, 0, SEEK_CUR), kept.count)
        }
        let stopped = try offsetAfterDrain(abortFired: true)
        #expect(stopped.offset < 1 << 20, "the loop read \(stopped.offset) bytes after the abort")
        #expect(stopped.kept == 0)
        let drained = try offsetAfterDrain(abortFired: false)
        #expect(drained.offset == length, "the loop stopped at \(drained.offset) with no abort")
        #expect(drained.kept == 0)
    }

    /// A streaming non-read call (`apply --3way` from standard input) whose stand-in prints through a background writer
    /// that outlives it (`( while :; do printf xxxxxxxx; done ) &`, then exits 0), DEBUG limit 64 KiB: the call returns
    /// `outputTooLarge` (the abort fires 2 s after git exited, the drain stops, the group is killed) instead of waiting for
    /// the writer. Bounded by the test's time limit.
    /// Revert (row j-drain-abort, end to end): the same edit as above. The deterministic proof is the test above; this
    /// one only hangs when the drain never meets an `EAGAIN` (a writer that stays ahead of the reader), so it can pass
    /// under the revert on a machine where the reader keeps up.
    @Test(.timeLimit(.minutes(1))) func aDrainingStreamEndsWhenAWriterOutlivesGit() async throws {
        let f = try J1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        try f.setAction("apply", "( while :; do printf xxxxxxxx; done ) & exit 0")
        let trust = f.trust(recorded: [f.common])
        do {
            let result = try await f.limited {
                try await f.scope(trust: trust) {
                    try await f.runner.runStreamingInput(["apply", "--3way"], in: f.repo, timeout: 30) { _ in }
                }
            }
            Issue.record("the call answered status \(result.status)")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .outputTooLarge)
        }
    }

    // MARK: X6i-3, the drain on the legs round 6i proved none of

    /// The drain of `aWriteThatPrintsTooMuchRunsToItsEnd` with the flood on STANDARD ERROR: a config-writing write
    /// (`remote add`) whose stand-in prints 1 MiB on stderr (DEBUG limit 64 KiB) and writes a marker only when that print
    /// succeeded, then runs the real git: the call throws `outputTooLarge`, AND the marker exists (the stderr reader read
    /// on, so the print never got `EPIPE`), AND the after-call steps saw status 0 (`replay=ok`), AND `<C>/config` holds
    /// the remote.
    /// Revert (proof, row j-drain-err): GitRunner.swift `run`, `errTask`'s `discardPastLimit: drains` → `discardPastLimit:
    /// false`: the reader stops at the limit and closes its end, the print dies on `EPIPE`, no marker is written.
    @Test(.timeLimit(.minutes(2))) func aWriteThatFloodsStderrRunsToItsEnd() async throws {
        let f = try J1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let marker = f.scratch + "/write-ran-to-its-end"
        try f.setAction("remote", "{ \(J1Fixture.flood(kib: 1024)); } >&2 && : > '\(marker)'")
        let trust = f.trust(recorded: [f.common])
        let capture = HostGitLogCapture()
        do {
            let result = try await f.limited {
                try await f.scope(trust: trust, capture: capture) {
                    try await f.runner.run(["remote", "add", "origin", "https://example.invalid/r.git"], in: f.repo)
                }
            }
            Issue.record("the write answered status \(result.status)")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .outputTooLarge)
        }
        #expect(FileManager.default.fileExists(atPath: marker), "the stderr print was cut at the limit")
        let after = capture.lines.map(\.line).filter { $0.hasPrefix("hostgit.profile.after ") }
        #expect(after.contains { $0.contains("replay=ok") }, "\(after)")
        #expect(try f.plain(["config", "remote.origin.url"], in: f.repo) == "https://example.invalid/r.git")
    }

    /// The same for `runStreamingInput`: `apply --3way` (a streaming write, class not read) whose stand-in prints 1 MiB on
    /// standard output (DEBUG limit 64 KiB), writes a marker when the print succeeded and exits 0: `outputTooLarge`, and the
    /// marker exists (the call was not torn down at its limit).
    /// Revert (proof, row j-drain-stream): GitRunner.swift `runStreamingInput`, `guard overflowed.claim(), !drains else {
    /// return }` → `guard overflowed.claim() else { return }`: the group is killed in the flood, no marker.
    @Test(.timeLimit(.minutes(2))) func aStreamingWriteThatPrintsTooMuchRunsToItsEnd() async throws {
        let f = try J1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let marker = f.scratch + "/streaming-write-ran-to-its-end"
        try f.setAction("apply", "\(J1Fixture.flood(kib: 1024)) && : > '\(marker)'; exit 0")
        let trust = f.trust(recorded: [f.common])
        let capture = HostGitLogCapture()
        do {
            let result = try await f.limited {
                try await f.scope(trust: trust, capture: capture) {
                    try await f.runner.runStreamingInput(["apply", "--3way"], in: f.repo, timeout: 60) { _ in }
                }
            }
            Issue.record("the streaming write answered status \(result.status)")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .outputTooLarge)
        }
        #expect(FileManager.default.fileExists(atPath: marker), "the streaming write was torn down at its limit")
        #expect(capture.lines.contains { $0.line.contains("reason=output-too-large") })
    }

    /// The same for `runRedirected` (standard output goes to a file; standard error is the captured stream): `remote add`
    /// whose stand-in prints 1 MiB on stderr (DEBUG limit 64 KiB) and writes a marker when the print succeeded, then runs
    /// the real git: `outputTooLarge`, the marker exists, and `<C>/config` holds the remote.
    /// Revert (proof, row j-drain-redir): GitRunner.swift `runRedirected`, `errTask`'s `discardPastLimit: drains` →
    /// `discardPastLimit: false`: the print dies on `EPIPE`, no marker.
    @Test(.timeLimit(.minutes(2))) func aRedirectedWriteThatPrintsTooMuchRunsToItsEnd() async throws {
        let f = try J1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let marker = f.scratch + "/redirected-write-ran-to-its-end"
        try f.setAction("remote", "{ \(J1Fixture.flood(kib: 1024)); } >&2 && : > '\(marker)'")
        let trust = f.trust(recorded: [f.common])
        do {
            let result = try await f.limited {
                try await f.scope(trust: trust) {
                    try await f.runner.runRedirected(
                        ["remote", "add", "origin", "https://example.invalid/r.git"], in: f.repo, timeout: 60)
                }
            }
            Issue.record("the redirected write answered status \(result.status)")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .outputTooLarge)
        }
        #expect(FileManager.default.fileExists(atPath: marker), "the redirected write's stderr was cut at the limit")
        #expect(try f.plain(["config", "remote.origin.url"], in: f.repo) == "https://example.invalid/r.git")
    }

    /// The set-up target: a `clone` into an agent folder (the no-location rule, a staged clone) whose stand-in prints 1 MiB
    /// on standard output (DEBUG limit 64 KiB), writes a marker when the print succeeded, then runs the real git: the call
    /// throws `outputTooLarge` AFTER git ran to its end, so the marker exists AND the finished clone was moved into place
    /// (`<parent>/copy/.git`).
    /// Revert (proof, row j-drain-setup): GitRunner.swift `drainsPastLimit`, `setsUp = true` → `setsUp = false` (a clone's
    /// target no longer drains): the group is killed in the flood, no marker, no clone.
    @Test(.timeLimit(.minutes(2))) func aSetUpThatPrintsTooMuchRunsToItsEnd() async throws {
        let f = try J1Fixture()
        defer { f.cleanup() }
        let source = try f.sourceRepository()
        let parent = f.agent + "/clones"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let marker = f.scratch + "/clone-ran-to-its-end"
        try f.setAction("clone", "\(J1Fixture.flood(kib: 1024)) && : > '\(marker)'")
        do {
            let result = try await f.limited {
                try await f.scope {
                    try await f.runner.run(["clone", "-q", source, "copy"], in: parent)
                }
            }
            Issue.record("the clone answered status \(result.status)")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .outputTooLarge)
        }
        #expect(FileManager.default.fileExists(atPath: marker), "the clone was killed at its limit")
        var info = stat()
        #expect(lstat(parent + "/copy/.git", &info) == 0, "the finished clone was not moved into place")
    }

    // MARK: X6i-4 / SP-S16, the two folders' spellings

    /// The agent-writable root is `<scratch>/alias`, a link to `<scratch>/real`; the data root is given as
    /// `<scratch>/alias/data`, whose `realpath` is `<scratch>/real/data` (outside every root by bytes). The checked index
    /// copies' folder refuses it (nil: inside) BEFORE it makes anything (`<scratch>/real/data` stays absent); a data root
    /// outside the root gets its canonical `host-git/index`.
    /// Revert (proof, row j-copydir-spell): HostGitIndexGuard.swift `HostGitStaging.copyDirectory`, its checks back to round
    /// 6h's single `trust.isInsideAgentWritableRoot(canonicalPath(directory))` after the `createDirectory` (one edit to the
    /// function's body): the exposed data root answers its canonical folder.
    @Test func theCheckedIndexCopyFolderAsksEverySpelling() throws {
        let f = try J1Fixture()
        defer { f.cleanup() }
        let (trust, exposed, outside) = try f.aliasedRoot()
        #expect(try HostGitStaging.testCopyDirectory(dataRoot: exposed, trust: trust) == nil)
        #expect(!J1Fixture.exists(f.scratch + "/real/data"), "the exposed data root was written to")
        let folder = try #require(try HostGitStaging.testCopyDirectory(dataRoot: outside, trust: trust))
        #expect(folder == J1Fixture.realPath(f.scratch + "/outside/data/host-git/index"))
    }

    /// The same for the write-back journal's folder (`IndexWriteBackJournal.directory`): nil for the exposed data root,
    /// nothing made; its canonical `host-git/index-journal` for the outside one.
    /// Revert (proof, row j-wbjournal-spell): HostGitIndexGuard.swift `IndexWriteBackJournal.directory`, its checks back to
    /// round 6h's single canonical question (one edit to the function's body): the exposed data root answers a folder.
    @Test func theWriteBackJournalFolderAsksEverySpelling() throws {
        let f = try J1Fixture()
        defer { f.cleanup() }
        let (trust, exposed, outside) = try f.aliasedRoot()
        #expect(try HostGitStaging.testJournalDirectory(dataRoot: exposed, trust: trust) == nil)
        #expect(!J1Fixture.exists(f.scratch + "/real/data"), "the exposed data root was written to")
        let folder = try #require(try HostGitStaging.testJournalDirectory(dataRoot: outside, trust: trust))
        #expect(folder == J1Fixture.realPath(f.scratch + "/outside/data/host-git/index-journal"))
    }

    // MARK: The supervisor's addenda P5 and P6

    /// P5: `HostGitTestHooks.spawnedArguments` reports the arguments of every git process the runner spawns, exactly as
    /// they are handed to git (everything after the executable): a located read `log -1 --format=%H` is among them, in its
    /// own order and after the rule's pins (so the list holds more than the three words).
    /// Revert (proof, seam): GitRunner.swift `pointAtExecutable`, the `HostGitTestHooks.spawnedArguments?(command.arguments)`
    /// line removed: nothing is reported.
    @Test(.timeLimit(.minutes(1))) func theSpawnSeamReportsACallsArguments() async throws {
        let f = try J1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let trust = f.trust(recorded: [f.common])
        let reported = J1Reported()
        _ = try await NucleicCore.GitRunner.HostGitTestHooks.$spawnedArguments.withValue({ reported.add($0) }) {
            try await f.scope(trust: trust) {
                try await f.runner.run(["log", "-1", "--format=%H"], in: f.repo)
            }
        }
        let call = ["log", "-1", "--format=%H"]
        // The rule puts the verb's own flags (`--no-ext-diff --no-textconv --no-color` for `log`) between the verb and the
        // call's other words, so the verb comes first and the rest follows as one run, in the call's own order.
        let found = reported.all.first { J1Reported.contains($0, verb: call[0], thenRun: Array(call.dropFirst())) }
        // Round 6k (RJ1-7): the messages print counts, never an argument list (a spawn's arguments can name a path or carry a
        // value that does not belong in a test log).
        let arguments = try #require(found, "no spawn reported the call among \(reported.all.count) reported")
        #expect(arguments.count > call.count, "the rule's pins are missing: \(arguments.count) arguments for \(call.count) words")
        #expect(!reported.all.contains { $0.first == f.bin + "/git" }, "the executable is not an argument")
    }

    /// P6: while `capturedOutputLimit` is forced to 64 KiB, the runner's own probe is bounded by it too (it throws
    /// `outputTooLarge` for a stand-in that prints 128 KiB), but not while `capturedOutputLimitSparesProbes` is true (the
    /// probe answers all 131,072 bytes, well under the 8 MiB a read keeps).
    /// Revert (proof, seam): GitRunner.swift `effectiveOutputLimit`, the condition `!(isProbe &&
    /// HostGitTestHooks.capturedOutputLimitSparesProbes)` → `true`: the second answer is `outputTooLarge`.
    @Test(.timeLimit(.minutes(1))) func theForcedLimitCanSpareTheProbes() async throws {
        let f = try J1Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let flood = f.scratch + "/flood"
        try f.setAction(
            "config", "if [ -f '\(flood)' ]; then \(J1Fixture.flood(kib: 128)); exit 0; fi; printf 'short\\n'; exit 0")
        let trust = f.trust(recorded: [f.common])
        let form = ["config", "--global", "--includes", "--show-scope", "--show-origin", "-z", "--list"]
        func probe(spares: Bool) async throws -> String {
            try await NucleicCore.GitRunner.HostGitTestHooks.$capturedOutputLimit.withValue(64 << 10) {
                try await NucleicCore.GitRunner.HostGitTestHooks.$capturedOutputLimitSparesProbes.withValue(spares) {
                    try await f.scope(trust: trust) {
                        let inert = await f.runner.inertProbe(trust: trust)
                        return try await inert(form, f.repo)
                    }
                }
            }
        }
        #expect(try await probe(spares: false) == "short\n")
        FileManager.default.createFile(atPath: flood, contents: nil)
        do {
            let answer = try await probe(spares: false)
            Issue.record("the probe answered \(answer.utf8.count) bytes under the forced limit")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .outputTooLarge)
        }
        let spared = try await probe(spares: true)
        #expect(spared.utf8.count == 128 << 10, "the spared probe answered \(spared.utf8.count) bytes")
    }
}

// MARK: - Fixture

/// The arguments the spawn seam reported, in order.
private final class J1Reported: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [[String]] = []

    func add(_ arguments: [String]) {
        lock.lock()
        calls.append(arguments)
        lock.unlock()
    }

    var all: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    /// Whether `needle` occurs in `haystack` as consecutive elements.
    static func contains(_ haystack: [String], run needle: [String]) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count else { return false }
        for start in 0...(haystack.count - needle.count) where Array(haystack[start..<(start + needle.count)]) == needle {
            return true
        }
        return false
    }

    /// Whether `verb` occurs in `haystack` and `needle` occurs after it as consecutive elements.
    static func contains(_ haystack: [String], verb: String, thenRun needle: [String]) -> Bool {
        guard let at = haystack.firstIndex(of: verb) else { return false }
        return contains(Array(haystack[(at + 1)...]), run: needle)
    }
}

/// A throwaway agent root, a data root, and a stand-in `git` that answers `git version`, sources an optional action, then
/// runs the real git. Below `<tmp>/nucleic-tests-6j1-<8 hex>`. Immutable, so a test can hand it to a task.
private final class J1Fixture: Sendable {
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
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6j1-\(tag)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = J1Fixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        action = scratch + "/action.sh"
        repo = agent + "/repo"
        for folder in [agent, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = J1Fixture.findRealGit() else {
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

    /// `body` with every captured stream limited to 64 KiB and the runner's own probes spared (P6), so only the CALL floods.
    func limited<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        try await NucleicCore.GitRunner.HostGitTestHooks.$capturedOutputLimit.withValue(64 << 10) {
            try await NucleicCore.GitRunner.HostGitTestHooks.$capturedOutputLimitSparesProbes.withValue(true) {
                try await body()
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

    /// The agent root `<scratch>/alias` (a link to `<scratch>/real`), the data root given through it
    /// (`<scratch>/alias/data`, which `realpath` puts at `<scratch>/real/data`: outside the root by bytes), and a data root
    /// outside the root.
    func aliasedRoot() throws -> (trust: HostGitTrustSnapshot, exposed: URL, outside: URL) {
        let real = scratch + "/real"
        let alias = scratch + "/alias"
        for folder in [real, scratch + "/outside/data"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: real)
        let trust = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [alias], exemptCommonDirectories: [])
        return (
            trust, URL(fileURLWithPath: alias + "/data", isDirectory: true),
            URL(fileURLWithPath: scratch + "/outside/data", isDirectory: true))
    }

    /// A repository with one commit outside the agent root (plain git): a clone source.
    func sourceRepository() throws -> String {
        let source = scratch + "/source repo"
        try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"], in: source)
        try "# source\n".write(toFile: source + "/README.md", atomically: true, encoding: .utf8)
        try plain(["add", "README.md"], in: source)
        try plain(
            ["-c", "user.name=s", "-c", "user.email=s@test.invalid", "-c", "commit.gpgsign=false", "commit", "-q",
             "-m", "one"], in: source)
        return source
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
        let box = J1ProcessBox(process)
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { box.terminateIfRunning() }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NucleicCore.GitError.commandFailed(
                command: "git " + (args.first ?? ""), status: process.terminationStatus, stderr: "")
        }
        return String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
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
private final class J1ProcessBox: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) { self.process = process }

    func terminateIfRunning() {
        if process.isRunning { process.terminate() }
    }
}
#endif
