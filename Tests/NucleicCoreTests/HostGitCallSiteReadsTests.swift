// H3 call sites fix (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md; the fifth delta review's section 3 and MF3):
// the app's reads of git's state files below a repository or an admin directory an agent can write, and the ship's
// removal of kept-out entries. An agent can replace any of those files by a FIFO (an ordinary read blocks for ever), a
// link (followed out of the repository) or a huge file (read whole). Each read is now bounded, never follows a link at
// the name or below the folder it starts from, and never blocks; each test says the line it protects and runs the call
// with a deadline, so a regression that blocks fails the test (the FIFO is then opened for writing to end the read)
// instead of hanging the suite.
//
// Real git in throwaway repositories under a fresh temporary directory, built with `Process` directly (no system or
// global config); only the probe and the ship go through the app's runner. The `.hostGitTestTrust` trait gives each test
// its own data root. The file uses links and FIFOs, so it is POSIX only.
//
// Not reached by a test here: the `SQUASH_MSG` read of `GitOperationReconciler.reconcileIntegration` (it needs a
// journaled squash interrupted mid-way, with the reconciler's runner); it is the same `readStateFile` the tests below
// exercise, and its `MERGE_HEAD` guard is the probe's blocker tested below.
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

@Suite("H3 call sites: git's state files are read bounded, without following a link, without blocking", .hostGitTestTrust)
struct HostGitCallSiteReadsTests {
    /// `GitOperationSafety.probe` reads `MERGE_HEAD`. A FIFO there does not block it, a link is not followed (the file it
    /// reaches names a commit, which the old read reported as the merge head), an over-long file is refused: in each case
    /// `mergeHead` is nil and the probe carries `mergeHeadUnreadable`, so it is not settled. An honest `MERGE_HEAD` still
    /// gives its first line. Protects `readStateFile("MERGE_HEAD", …, limit: mergeHeadLimit)` in `probe` (the old
    /// `String(contentsOfFile:)` blocked on the FIFO, followed the link and read the long file whole) and the two
    /// `probe.blockers.append(mergeHeadUnreadable)` lines.
    @Test func probeReadsMergeHeadBoundedAndNeverThroughALink() async throws {
        let fixture = try CS.Fixture()
        defer { fixture.remove() }
        let mergeHead = fixture.common + "/MERGE_HEAD"
        let head = try CS.git(["rev-parse", "HEAD"], in: fixture.work)
        let work = fixture.work

        try CS.makeFIFO(mergeHead)
        let viaFIFO = await CS.boundedAsync(unblocking: [mergeHead]) {
            await GitOperationSafety.probe(work, git: GitRunner())
        }
        guard case .finished(let blocked) = viaFIFO else {
            Issue.record("the probe blocked on a FIFO named MERGE_HEAD")
            return
        }
        #expect(blocked.mergeHead == nil)
        #expect(blocked.blockers.contains(GitOperationSafety.mergeHeadUnreadable))
        #expect(!blocked.isSettled)
        try FileManager.default.removeItem(atPath: mergeHead)

        try CS.write(head + "\n", to: fixture.outside + "/merge-head")
        try FileManager.default.createSymbolicLink(atPath: mergeHead, withDestinationPath: fixture.outside + "/merge-head")
        let viaLink = await GitOperationSafety.probe(work, git: GitRunner())
        #expect(viaLink.mergeHead == nil)
        #expect(viaLink.blockers.contains(GitOperationSafety.mergeHeadUnreadable))
        try FileManager.default.removeItem(atPath: mergeHead)

        try CS.write(head + "\n" + String(repeating: "\n", count: GitOperationSafety.mergeHeadLimit), to: mergeHead)
        let overLong = await GitOperationSafety.probe(work, git: GitRunner())
        #expect(overLong.mergeHead == nil)
        #expect(overLong.blockers.contains(GitOperationSafety.mergeHeadUnreadable))

        try CS.write(head + "\n", to: mergeHead)
        let honest = await GitOperationSafety.probe(work, git: GitRunner())
        #expect(honest.mergeHead == head)
        #expect(!honest.blockers.contains(GitOperationSafety.mergeHeadUnreadable))
    }

}

// MARK: - Helpers (private to this file)

private enum CS {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// A repository `<scratch>/repo` (one empty commit on `main`) and a folder `<scratch>/outside`, every path canonical.
    struct Fixture {
        let scratch: String
        let work: String
        let outside: String
        var common: String { work + "/.git" }

        init() throws {
            scratch = CS.realPath(FileManager.default.temporaryDirectory.path) + "/nucleic-h3cs-" + UUID().uuidString
            work = scratch + "/repo"
            outside = scratch + "/outside"
            do {
                try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
                try CS.git(["init", "-q", "-b", "main", work], in: work)
                try CS.git(["commit", "-q", "--allow-empty", "-m", "initial"], in: work)
            } catch {
                try? FileManager.default.removeItem(atPath: scratch)
                throw error
            }
        }

        func remove() {
            try? FileManager.default.removeItem(atPath: scratch)
        }

        /// `git worktree add -b cs/<name> <repo>/.nucleic/worktrees/<name>`; its admin directory is `<C>/worktrees/<name>`.
        func addWorktree(_ name: String) throws -> String {
            let path = work + "/.nucleic/worktrees/" + name
            try CS.git(["worktree", "add", "-q", "-b", "cs/" + name, path], in: work)
            return path
        }
    }

    /// How a call run with a deadline ended.
    enum Bounded<T: Sendable & Equatable>: Equatable {
        case finished(T)
        case blocked
    }

    /// `body` on a thread of its own; `.blocked` when it has not returned after 5 seconds (each FIFO in `fifos` is then
    /// opened for writing, which ends a read blocked on it, so the thread does not outlive the test).
    static func bounded<T: Sendable & Equatable>(
        unblocking fifos: [String], _ body: @escaping @Sendable () -> T
    ) async -> Bounded<T> {
        let box = Box<T>()
        let completion = Completion()
        Thread.detachNewThread {
            box.set(body())
            completion.finish()
        }
        return await outcome(box, completion, fifos)
    }

    /// The same for an async `body`, run as a detached task.
    static func boundedAsync<T: Sendable & Equatable>(
        unblocking fifos: [String], _ body: @escaping @Sendable () async -> T
    ) async -> Bounded<T> {
        let box = Box<T>()
        let completion = Completion()
        Task.detached {
            box.set(await body())
            completion.finish()
        }
        return await outcome(box, completion, fifos)
    }

    private static func outcome<T: Sendable & Equatable>(
        _ box: Box<T>, _ completion: Completion, _ fifos: [String]
    ) async -> Bounded<T> {
        if await completion.wait(seconds: 5), let value = box.value { return .finished(value) }
        for fifo in fifos { unblock(fifo) }
        _ = await completion.wait(seconds: 5)
        return .blocked
    }

    final class Box<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: T?
        var value: T? { lock.withLock { stored } }
        func set(_ value: T) { lock.withLock { stored = value } }
    }

    /// A one-shot flag set on one thread and awaited on another, with a deadline, never by sleeping: the wait blocks a
    /// thread of its own, not one of the concurrency pool's.
    final class Completion: @unchecked Sendable {
        private let condition = NSCondition()
        private var done = false

        func finish() {
            condition.lock()
            done = true
            condition.broadcast()
            condition.unlock()
        }

        func wait(seconds: TimeInterval) async -> Bool {
            await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    let deadline = Date().addingTimeInterval(seconds)
                    self.condition.lock()
                    while !self.done, self.condition.wait(until: deadline) {}
                    let value = self.done
                    self.condition.unlock()
                    continuation.resume(returning: value)
                }
            }
        }
    }

    /// A journal record as the app writes it, with operation ID `id` (any text: the tests plant hostile ones).
    static func recordJSON(_ id: String, fixture: Fixture) throws -> String {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let identity = GitOperationSafety.CheckoutIdentity(
            worktreePath: fixture.work, gitDir: fixture.common, commonDir: fixture.common)
        let record = GitOperationRecord(
            schemaVersion: GitOperationRecord.currentSchemaVersion, operationID: id,
            kind: GitOperationRecord.integrateKind, createdAt: date, updatedAt: date,
            owner: .current, commonDir: fixture.common,
            target: .init(
                checkout: identity, ref: "main", oidBefore: String(repeating: "0", count: 40),
                originalBranch: "main", originalHeadOID: nil),
            source: .init(checkout: identity, branch: "cs/w", oid: String(repeating: "1", count: 40)),
            strategy: "merge", commitMessage: "m", stash: nil, resultOID: nil, resync: nil,
            phase: .intent, outcome: nil, attention: nil, acknowledgedAt: nil, history: [])
        return String(decoding: try GitOperationJournal.encode(record), as: UTF8.self)
    }

    /// `<file name>=record|unreadable` for each entry, in the journal's order sorted by name.
    static func summary(_ entries: [GitOperationJournal.Entry]) -> [String] {
        entries.map { entry -> String in
            switch entry {
            case .record(let record): return record.operationID + ".json=record"
            case .unreadable(let path, _): return (path as NSString).lastPathComponent + "=unreadable"
            case .newerBuild(let path, _): return (path as NSString).lastPathComponent + "=newer-build"
            }
        }.sorted()
    }

    static func environment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        return environment
    }

    /// `git <arguments>` in `directory` (plain git, never the app's runner), with an identity and no hooks or signing;
    /// its standard output, trimmed; throws on a non-zero exit.
    @discardableResult
    static func git(_ arguments: [String], in directory: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "git", "-c", "user.name=Nucleic Test", "-c", "user.email=test@nucleic.invalid",
            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
        ] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        process.environment = environment()
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(description: "git \(arguments.first ?? "") exited \(process.terminationStatus)")
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// `path` with the scratch folder shown as `<scratch>`, for messages.
    static func placeholder(_ path: String, _ scratch: String) -> String {
        path.replacingOccurrences(of: scratch, with: "<scratch>")
    }

    static func write(_ text: String, to path: String) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    /// Nil for anything that is not a regular file, by `lstat` (a link or a FIFO is never opened).
    static func read(_ path: String) -> String? {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              let data = FileManager.default.contents(atPath: path)
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func makeFIFO(_ path: String) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        guard mkfifo(path, 0o600) == 0 else { throw Failure(description: "mkfifo failed with errno \(errno)") }
    }

    /// Opens and closes the FIFO's write end without blocking, which ends a read blocked on it.
    static func unblock(_ fifo: String) {
        let descriptor = open(fifo, O_WRONLY | O_NONBLOCK)
        if descriptor >= 0 { _ = close(descriptor) }
    }

    /// By `lstat`: a link, dangling or not, counts as present.
    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    static func isDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }
}

// H3 journal fix: what a journal record holds is not trusted either. The files a record's operation creates, locks,
// removes or renames are `<C>/nucleic-operations/<id>.{json,lock}` (and the durable write's `.tmp-<uuid>` beside them),
// named by an ID that must have the app's own form; the record recovery acts on is the one `claim` re-reads, checked
// again there (`GitOperationRecordCheck`).
@Suite("H3 journal fix: a record names only its own operation's files, in its own repository", .hostGitTestTrust)
struct HostGitJournalRecordBindingTests {
    /// `claim` refuses every ID that is not `gop-` and lowercase letters, digits and dashes before anything is opened:
    /// the old one-component guard let `..`, `victim` or `gop-a.lock` through, so a claim of `victim` created nothing new
    /// but locked and then removed `<folder>/victim.lock` (a record `victim.json` did not exist), and `..` locked and
    /// removed `<folder>/...lock`. A record whose ID is its own file name but not of the app's form is unreadable. The
    /// one honest operation, finished, removes exactly its own two files. Protects the `isOperationID` guard at the top
    /// of `claim` and the `isOperationID(op)` line of `GitOperationRecordCheck.shapeRejection` (through `entries()`).
    @Test func locksAndRecordsAreNamedOnlyByTheRecordsOwnID() async throws {
        let fixture = try CS.Fixture()
        defer { fixture.remove() }
        let journal = GitOperationJournal(commonDir: fixture.common)
        let folder = journal.directory
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try CS.write("someone else's lock\n", to: folder + "/victim.lock")
        try CS.write(CS.recordJSON("gop-other", fixture: fixture), to: folder + "/gop-other.json")
        let listing = { ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted() }
        let before = listing()

        for id in ["..", ".", "victim", "gop-", "gop-A", "gop-a.lock", "gop-a b", "gop-\u{E9}", "-gop-a", "gop-a\u{0}"] {
            #expect(throws: (any Error).self, "\(id.debugDescription)") { _ = try journal.claim(id) }
            #expect(listing() == before, "\(id.debugDescription)")
        }
        #expect(CS.read(folder + "/victim.lock") == "someone else's lock\n")

        try CS.write(CS.recordJSON("GOP-X", fixture: fixture), to: folder + "/GOP-X.json")
        try CS.write(CS.recordJSON("gop-x.lock", fixture: fixture), to: folder + "/gop-x.lock.json")
        #expect(CS.summary(try journal.entries()) == [
            "GOP-X.json=unreadable", "gop-other.json=record", "gop-x.lock.json=unreadable",
        ])

        let lease = try #require(try journal.claim("gop-other"))
        try lease.update { $0.phase = .completed }
        lease.finish()
        #expect(!CS.exists(folder + "/gop-other.json"))
        #expect(!CS.exists(folder + "/gop-other.lock"))
        #expect(CS.read(folder + "/victim.lock") == "someone else's lock\n")
        #expect(CS.exists(folder + "/GOP-X.json"))
        #expect(CS.exists(folder + "/gop-x.lock.json"))
    }

    /// A record listed honestly and rewritten before the claim (same ID, its target checkout now repository B's work
    /// tree): `entries()` reports it unreadable, and `claim`, which re-reads it under the lock, throws
    /// `GitOperationRecordRejected` instead of handing out the record recovery would act on, and releases the lock (the
    /// honest record, put back, is claimed). Protects the `GitOperationRecordCheck.rejection` check in `claim` (the
    /// listing's check alone does not cover a rewrite between the two reads).
    @Test func aRecordRewrittenToNameAnotherRepositoryIsNeverHandedOut() async throws {
        let a = try CS.Fixture()
        defer { a.remove() }
        let b = try CS.Fixture()
        defer { b.remove() }
        let journal = GitOperationJournal(commonDir: a.common)
        let file = journal.directory + "/gop-s.json"
        try CS.write(CS.recordJSON("gop-s", fixture: a), to: file)
        #expect(CS.summary(try journal.entries()) == ["gop-s.json=record"])

        var rewritten = try GitOperationJournal.decode(Data(CS.recordJSON("gop-s", fixture: a).utf8))
        rewritten.target.checkout.worktreePath = b.work
        try GitOperationJournal.encode(rewritten).write(to: URL(fileURLWithPath: file))
        #expect(CS.summary(try journal.entries()) == ["gop-s.json=unreadable"])
        #expect(throws: GitOperationRecordRejected.self) { _ = try journal.claim("gop-s") }

        try CS.write(CS.recordJSON("gop-s", fixture: a), to: file)
        let lease = try #require(try journal.claim("gop-s"))
        #expect(lease.record.target.checkout.worktreePath == a.work)
        lease.abandon()
    }

}
#endif
