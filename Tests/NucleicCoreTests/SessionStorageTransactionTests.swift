import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@testable import NucleicCore

// Compress and extract as one storage transaction (docs/INCIDENT_2026-10-23_CANARY_JETSAM.md D1,
// D2). The invariant under test: every state a crash, a kill or a failed syscall can leave holds
// exactly one authoritative complete copy of the session; reconcile settles it without deleting
// anything else; and a second reconcile changes nothing.
//
// Every test pins the archive-mutation switch with `SessionStorageArchiver.$mutationsOverride`
// and installs its fault hook with `$faultHook` (both task-local), so concurrently running suites
// neither see the hook nor flip the switch under each other.

private typealias Archiver = SessionStorageArchiver
private typealias Manifest = SessionStorageArchiver.MemberManifest

private let mainID = "AAAAAAAA-1111-2222-3333-444444444444"
private let siblingID = "BBBBBBBB-1111-2222-3333-444444444444"

/// Thread-safe accumulator for hook observations.
private final class Recorder<Item>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Item] = []
    func append(_ item: Item) {
        lock.lock()
        items.append(item)
        lock.unlock()
    }
    var all: [Item] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}

/// A one-shot flag the error hook flips the first time it fires.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}

private func withTransaction<R>(
    mutations: Bool = true, hook: Archiver.FaultHook? = nil, _ body: () throws -> R
) rethrows -> R {
    try Archiver.$mutationsOverride.withValue(mutations) {
        try Archiver.$faultHook.withValue(hook) { try body() }
    }
}

private func systemTool(_ candidates: [String]) -> String {
    candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? candidates[0]
}

private func run(_ tool: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw Archiver.ArchiveError.tarFailed(status: process.terminationStatus, stderr: "\(tool) \(arguments)")
    }
}

private let tarPath = systemTool(["/usr/bin/tar", "/bin/tar"])
private let cpPath = systemTool(["/bin/cp", "/usr/bin/cp"])

private func scratchDirectory(_ label: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("nucleic-txn-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func write(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

/// Incompressible bytes (so archive sizes track the input).
private func randomData(_ count: Int) -> Data {
    var generator = SystemRandomNumberGenerator()
    var words = [UInt64](repeating: 0, count: (count + 7) / 8)
    for index in words.indices { words[index] = generator.next() }
    return words.withUnsafeBytes { Data($0.prefix(count)) }
}

/// A `sessions/` root holding the session under test, an unrelated sibling session, and an
/// unrelated file — the last two must survive every reconcile untouched.
private struct Fixture {
    let base: URL
    var root: URL { base.appendingPathComponent("sessions", isDirectory: true) }
    var dir: URL { root.appendingPathComponent(mainID, isDirectory: true) }
    var archive: URL { Archiver.archiveURL(forSessionDir: dir) }
    var sibling: URL { root.appendingPathComponent(siblingID, isDirectory: true) }
    var notes: URL { root.appendingPathComponent("notes.txt") }

    func cleanup() { Archiver.removeCopy(base) }
}

private func makeFixture(
    root base: URL? = nil, prunable: Bool = false, excluded: Bool = true, bulk: Int = 0
) throws -> Fixture {
    let fixture = Fixture(base: try base ?? scratchDirectory("fixture"))
    let dir = fixture.dir
    let home = dir.appendingPathComponent("claude-home", isDirectory: true)
    try write("{\"header\":true}\n{\"seq\":1}\n{\"seq\":2}\n", to: dir.appendingPathComponent("transcript.jsonl"))
    try write("render", to: dir.appendingPathComponent("transcript.render-index.jsonl"))
    try write("{\"hasCompletedOnboarding\":true}", to: home.appendingPathComponent(".claude.json"))
    try write("native", to: home.appendingPathComponent("projects/cwd/backend.jsonl"))
    try write("{}", to: home.appendingPathComponent("settings.json"))
    try FileManager.default.createDirectory(
        at: home.appendingPathComponent("empty", isDirectory: true), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
        atPath: home.appendingPathComponent("link").path, withDestinationPath: "projects/cwd/backend.jsonl")
    if excluded {
        try write("cache", to: home.appendingPathComponent(".cache/pip/blob"))
        try write("debug", to: home.appendingPathComponent("debug/latest.txt"))
    }
    if prunable {
        try write("tmp", to: home.appendingPathComponent(".codex/.tmp/bundle"))
        try write("srv", to: home.appendingPathComponent(".codex/plugins/.plugin-appserver/codex"))
        try write("thread", to: home.appendingPathComponent(".codex/sessions/2026/native.jsonl"))
    }
    if bulk > 0 { try randomData(bulk).write(to: home.appendingPathComponent("bulk.bin")) }
    try write("{\"header\":true}\n", to: fixture.sibling.appendingPathComponent("transcript.jsonl"))
    try write("unrelated", to: fixture.notes)
    return fixture
}

/// Pack the directory the way builds before archive exclusions did (a plain recursive tar) and
/// remove it, leaving only the archive.
private func packLegacy(_ fixture: Fixture) throws {
    try run(tarPath, ["-czf", fixture.archive.path, "-C", fixture.root.path, mainID])
    try FileManager.default.removeItem(at: fixture.dir)
}

/// What the archive (or directory) holds minus the regenerable members archives never keep.
private func kept(_ manifest: Manifest) -> Manifest {
    Manifest(members: manifest.members.filter {
        !Archiver.isExcludedArchiveMember($0.key, sessionName: mainID)
    })
}

/// The kept content of the one authoritative copy under `root`, or nil when there is not exactly
/// one (both or neither).
private func authoritativeKept(_ root: URL) throws -> Manifest? {
    let dir = root.appendingPathComponent(mainID, isDirectory: true)
    let archive = Archiver.archiveURL(forSessionDir: dir)
    let fm = FileManager.default
    let hasDir = fm.fileExists(atPath: dir.path)
    guard hasDir != fm.fileExists(atPath: archive.path) else { return nil }
    if hasDir { return kept(try Archiver.archiveMemberList(of: dir, applyingExclusions: false)) }
    let scratch = try scratchDirectory("extract")
    defer { Archiver.removeCopy(scratch) }
    return kept(try Archiver.manifestOfArchive(
        archive, verifyRoot: scratch.appendingPathComponent("x"), sessionName: mainID))
}

private func fingerprint(_ url: URL) throws -> Manifest {
    try Archiver.archiveMemberList(of: url, applyingExclusions: false)
}

/// Copy the whole sessions root as a crash would leave it.
private func snapshot(_ root: URL) throws -> URL {
    let base = try scratchDirectory("snapshot")
    let copy = base.appendingPathComponent("sessions", isDirectory: true)
    try run(cpPath, ["-a", root.path, copy.path])
    return copy
}

private func entries(_ root: URL) -> Set<String> {
    Set((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
}

private struct Bystanders: Equatable {
    let sibling: Manifest
    let notes: Data

    init(_ root: URL) throws {
        sibling = try fingerprint(root.appendingPathComponent(siblingID, isDirectory: true))
        notes = try Data(contentsOf: root.appendingPathComponent("notes.txt"))
    }
}

/// Reconcile `root` alone and require the invariant: exactly one authoritative copy holding
/// `expected`, no transient or quarantined leftovers, the bystanders untouched, and a second
/// reconcile that changes nothing.
private func expectSettled(
    _ root: URL, expected: Manifest, bystanders: Bystanders, _ label: String,
    sourceLocation: SourceLocation = #_sourceLocation
) throws {
    let dir = root.appendingPathComponent(mainID, isDirectory: true)
    let first = withTransaction { Archiver.reconcile(sessionDir: dir) }
    #expect(first.failures.isEmpty, "\(label): \(first.failures)", sourceLocation: sourceLocation)
    #expect(first.quarantined.isEmpty, "\(label): quarantined \(first.quarantined)", sourceLocation: sourceLocation)
    #expect(first.state == .directoryOnly || first.state == .archiveOnly,
            "\(label): \(first.state)", sourceLocation: sourceLocation)
    let left = entries(root).subtracting([mainID, "\(mainID).tar.gz", siblingID, "notes.txt"])
    #expect(left.isEmpty, "\(label): leftovers \(left.sorted())", sourceLocation: sourceLocation)
    #expect(try authoritativeKept(root) == expected, "\(label): content", sourceLocation: sourceLocation)
    #expect(try Bystanders(root) == bystanders, "\(label): bystanders", sourceLocation: sourceLocation)

    let settled = try fingerprint(root)
    let second = withTransaction { Archiver.reconcile(sessionDir: dir) }
    #expect(second.isClean, "\(label): second reconcile \(second)", sourceLocation: sourceLocation)
    #expect(try fingerprint(root) == settled, "\(label): second reconcile changed the tree",
            sourceLocation: sourceLocation)
}

/// The fault points a crash matrix snapshots at (the per-entry walk and tar's pid are seams for
/// other tests, not transaction states).
private func isMatrixPoint(_ point: Archiver.FaultPoint) -> Bool {
    switch point {
    case .walkEntry, .tarStarted: return false
    default: return true
    }
}

/// The four transactions, each from its own starting state.
private enum Operation: String, CaseIterable, CustomStringConvertible {
    case compress, unpack, prune, slim

    var description: String { rawValue }

    func prepare() throws -> Fixture {
        switch self {
        case .compress:
            return try makeFixture()
        case .unpack:
            let fixture = try makeFixture()
            try withTransaction { try Archiver.compress(sessionDir: fixture.dir) }
            return fixture
        case .prune:
            let fixture = try makeFixture(prunable: true)
            try packLegacy(fixture)
            return fixture
        case .slim:
            let fixture = try makeFixture()
            try packLegacy(fixture)
            return fixture
        }
    }

    func perform(_ fixture: Fixture) throws {
        switch self {
        case .compress:
            try Archiver.compress(sessionDir: fixture.dir, requiredMembers: ["transcript.jsonl"])
        case .unpack:
            _ = Archiver.ensureUnpacked(sessionDir: fixture.dir)
        case .prune:
            _ = try Archiver.pruneHistoricCodexRuntime(sessionDir: fixture.dir)
        case .slim:
            _ = try Archiver.slimArchive(sessionDir: fixture.dir, requiredMembers: ["transcript.jsonl"])
        }
    }
}

@Suite("Session storage transaction — crash matrix")
struct SessionStorageCrashMatrixTests {
    @Test(arguments: Operation.allCases)
    fileprivate func everyCrashPointReconcilesToOneCompleteCopy(_ operation: Operation) throws {
        let fixture = try operation.prepare()
        defer { fixture.cleanup() }
        let expected = try #require(try authoritativeKept(fixture.root))
        let bystanders = try Bystanders(fixture.root)
        let snapshots = Recorder<(String, URL)>()
        let hook: Archiver.FaultHook = { point in
            guard isMatrixPoint(point) else { return }
            snapshots.append((point.description, try snapshot(fixture.root)))
        }
        try withTransaction(hook: hook) { try operation.perform(fixture) }

        let points = snapshots.all.map(\.0)
        switch operation {
        case .compress:
            for point in ["afterMemberWalk", "afterPartialWrite", "afterVerify", "afterPublishArchive",
                          "afterRetireRename", "deletingEntry(0)"]
            { #expect(points.contains(point), "\(operation) never reached \(point)") }
            #expect(Archiver.isArchived(sessionDir: fixture.dir))
        case .unpack:
            for point in ["afterStageExtract", "afterStagedValidate", "afterPublishDir", "beforeConsumeArchive"] {
                #expect(points.contains(point), "\(operation) never reached \(point)")
            }
            #expect(FileManager.default.fileExists(atPath: fixture.dir.path))
            #expect(!FileManager.default.fileExists(atPath: fixture.archive.path))
        case .prune:
            for point in ["afterPublishDir", "afterPartialWrite", "afterPublishArchive", "afterRetireRename"] {
                #expect(points.contains(point), "\(operation) never reached \(point)")
            }
            #expect(!Archiver.containsPrunableCodexRuntime(sessionDir: fixture.dir))
        case .slim:
            for point in ["afterStagedValidate", "afterPartialWrite", "afterVerify", "afterPublishArchive"] {
                #expect(points.contains(point), "\(operation) never reached \(point)")
            }
            #expect(!Archiver.containsSlimmableContent(sessionDir: fixture.dir))
        }

        try expectSettled(fixture.root, expected: expected, bystanders: bystanders, "\(operation) finished")
        for (label, copy) in snapshots.all {
            defer { Archiver.removeCopy(copy.deletingLastPathComponent()) }
            try expectSettled(copy, expected: expected, bystanders: bystanders, "\(operation) crash at \(label)")
        }
    }

    /// A crash inside reconcile itself (directory beside an equal archive → retire).
    @Test func crashesInsideReconcileAlsoSettle() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let expected = try #require(try authoritativeKept(fixture.root))
        let bystanders = try Bystanders(fixture.root)
        try withTransaction { try Archiver.compress(sessionDir: fixture.dir) }
        // An extraction beside the archive, as the containment-era staged restore leaves it.
        try run(tarPath, ["-xpzf", fixture.archive.path, "-C", fixture.root.path])
        let snapshots = Recorder<(String, URL)>()
        let report = try withTransaction(hook: { point in
            guard isMatrixPoint(point) else { return }
            snapshots.append((point.description, try snapshot(fixture.root)))
        }) { Archiver.reconcile(sessionDir: fixture.dir) }
        #expect(report.applied == [.retireDirEqualToArchive])
        #expect(snapshots.all.contains { $0.0 == "reconcile(retireDirEqualToArchive)" })
        try expectSettled(fixture.root, expected: expected, bystanders: bystanders, "reconcile finished")
        for (label, copy) in snapshots.all {
            defer { Archiver.removeCopy(copy.deletingLastPathComponent()) }
            try expectSettled(copy, expected: expected, bystanders: bystanders, "reconcile crash at \(label)")
        }
    }
}

@Suite("Session storage transaction — error matrix")
struct SessionStorageErrorMatrixTests {
    private static let codes: [(String, Int32)] = [
        ("ENOSPC", ENOSPC), ("EBUSY", EBUSY), ("EIO", EIO), ("EACCES", EACCES),
    ]

    /// The points a clean run of `operation` passes, trimmed to the first and last delete entry.
    private func tracePoints(_ operation: Operation) throws -> [Archiver.FaultPoint] {
        let fixture = try operation.prepare()
        defer { fixture.cleanup() }
        let points = Recorder<Archiver.FaultPoint>()
        try withTransaction(hook: { point in
            if isMatrixPoint(point) { points.append(point) }
        }) { try operation.perform(fixture) }
        let deletes = points.all.filter { if case .deletingEntry = $0 { return true }; return false }
        return points.all.filter {
            guard case .deletingEntry = $0 else { return true }
            return $0 == deletes.first || $0 == deletes.last
        }
    }

    @Test(arguments: Operation.allCases)
    fileprivate func everyErrnoAtEveryPointLeavesOneCompleteCopy(_ operation: Operation) throws {
        let points = try tracePoints(operation)
        #expect(!points.isEmpty)
        for point in points {
            for (name, code) in Self.codes {
                let fixture = try operation.prepare()
                defer { fixture.cleanup() }
                let expected = try #require(try authoritativeKept(fixture.root))
                let bystanders = try Bystanders(fixture.root)
                let once = Once()
                let hook: Archiver.FaultHook = { reached in
                    guard reached == point, once.claim() else { return }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
                }
                _ = try? withTransaction(hook: hook) { try operation.perform(fixture) }
                try expectSettled(
                    fixture.root, expected: expected, bystanders: bystanders,
                    "\(operation): \(name) at \(point)")
            }
        }
    }
}

@Suite("Session storage transaction — legacy and leftover states")
struct SessionStorageLegacyStateTests {
    private func quarantineDirectories(_ root: URL) -> [URL] {
        entries(root).filter { $0.hasPrefix(".\(mainID).quarantine-") }.sorted()
            .map { root.appendingPathComponent($0, isDirectory: true) }
    }

    /// D1's old ending: the archive was published, the recursive delete died midway.
    @Test func partialDirectoryBesideACompleteArchiveIsQuarantinedNotDeleted() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try withTransaction { try Archiver.compress(sessionDir: fixture.dir) }
        let archived = try Data(contentsOf: fixture.archive)
        try run(tarPath, ["-xpzf", fixture.archive.path, "-C", fixture.root.path])
        try FileManager.default.removeItem(at: fixture.dir.appendingPathComponent("transcript.jsonl"))

        let report = withTransaction { Archiver.reconcile(sessionDir: fixture.dir) }
        #expect(report.applied == [.quarantineDirInsideArchive])
        #expect(report.state == .archiveOnly)
        #expect(try Data(contentsOf: fixture.archive) == archived)
        let quarantine = try #require(quarantineDirectories(fixture.root).first)
        #expect(FileManager.default.fileExists(
            atPath: quarantine.appendingPathComponent("\(mainID)/claude-home/.claude.json").path))
        #expect(FileManager.default.fileExists(atPath: quarantine.appendingPathComponent("reason.json").path))
        #expect(Archiver.isQuarantined(Archiver.TransactionNames(sessionDir: fixture.dir)))
        #expect(withTransaction { Archiver.reconcile(sessionDir: fixture.dir) }.isClean)
    }

    /// An archive left from an earlier pass beside a directory whose transcript grew since:
    /// the directory wins and the stale archive is kept in quarantine.
    @Test func directoryWithAnExtendedTranscriptBesideAStaleArchiveWins() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try withTransaction { try Archiver.compress(sessionDir: fixture.dir) }
        let stale = try Data(contentsOf: fixture.archive)
        try run(tarPath, ["-xpzf", fixture.archive.path, "-C", fixture.root.path])
        let transcript = fixture.dir.appendingPathComponent("transcript.jsonl")
        let handle = try FileHandle(forWritingTo: transcript)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"seq\":3}\n".utf8))
        try handle.close()
        let extended = try Data(contentsOf: transcript)

        let report = withTransaction { Archiver.reconcile(sessionDir: fixture.dir) }
        #expect(report.applied == [.quarantineArchiveBesideDir])
        #expect(report.state == .directoryOnly)
        #expect(try Data(contentsOf: transcript) == extended)
        let quarantine = try #require(quarantineDirectories(fixture.root).first)
        #expect(try Data(contentsOf: quarantine.appendingPathComponent("\(mainID).tar.gz")) == stale)
    }

    /// D2's old ending: tar extracted straight into `sessions/` and died midway.
    @Test func extractionIntoAPartialDirectoryKeepsTheArchive() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try withTransaction { try Archiver.compress(sessionDir: fixture.dir) }
        let archived = try Data(contentsOf: fixture.archive)
        try run(tarPath, ["-xpzf", fixture.archive.path, "-C", fixture.root.path,
                          "\(mainID)/transcript.jsonl"])

        // A read prefers the directory and deletes nothing…
        #expect(withTransaction { Archiver.ensureUnpacked(sessionDir: fixture.dir) })
        #expect(try Data(contentsOf: fixture.archive) == archived)
        // …and the full reconcile lets the complete archive win.
        let report = withTransaction { Archiver.reconcile(sessionDir: fixture.dir) }
        #expect(report.applied == [.quarantineDirInsideArchive])
        #expect(try Data(contentsOf: fixture.archive) == archived)
        #expect(withTransaction { Archiver.ensureUnpacked(sessionDir: fixture.dir) })
        #expect(try String(contentsOf: fixture.dir.appendingPathComponent("claude-home/settings.json"), encoding: .utf8) == "{}")
    }

    @Test func slimStagingLeftoverIsRemovedBesideTheArchive() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        try packLegacy(fixture)
        let archived = try Data(contentsOf: fixture.archive)
        let slim = fixture.root.appendingPathComponent(".\(mainID).slim", isDirectory: true)
        try run(tarPath, ["-xpzf", fixture.archive.path, "-C", fixture.root.path])
        try FileManager.default.createDirectory(at: slim, withIntermediateDirectories: false)
        try FileManager.default.moveItem(at: fixture.dir, to: slim.appendingPathComponent(mainID))

        let report = withTransaction { Archiver.reconcile(sessionDir: fixture.dir) }
        #expect(report.applied == [.removeStagingCopy])
        #expect(!FileManager.default.fileExists(atPath: slim.path))
        #expect(try Data(contentsOf: fixture.archive) == archived)
    }

    @Test func retiredAloneIsRestoredAndDeletingAloneIsQuarantined() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let names = Archiver.TransactionNames(sessionDir: fixture.dir)
        let before = try fingerprint(fixture.dir)
        try FileManager.default.moveItem(at: fixture.dir, to: names.retired)
        let restored = withTransaction { Archiver.reconcile(sessionDir: fixture.dir) }
        #expect(restored.applied == [.restoreRetired])
        #expect(try fingerprint(fixture.dir) == before)

        try FileManager.default.moveItem(at: fixture.dir, to: names.deleting)
        let kept = withTransaction { Archiver.reconcile(sessionDir: fixture.dir) }
        #expect(kept.applied == [.quarantineDeleting])
        #expect(kept.state == .neither)
        let quarantine = try #require(quarantineDirectories(fixture.root).first)
        #expect(FileManager.default.fileExists(
            atPath: quarantine.appendingPathComponent(".\(mainID).deleting/transcript.jsonl").path))
    }

    @Test func populatedUnpackWithoutAnArchiveIsQuarantined() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let names = Archiver.TransactionNames(sessionDir: fixture.dir)
        try FileManager.default.createDirectory(at: names.unpack, withIntermediateDirectories: false)
        try FileManager.default.moveItem(at: fixture.dir, to: names.unpack.appendingPathComponent(mainID))
        let report = withTransaction { Archiver.reconcile(sessionDir: fixture.dir) }
        #expect(report.applied == [.quarantineOrphanCopy])
        #expect(quarantineDirectories(fixture.root).count == 1)
        #expect(!FileManager.default.fileExists(atPath: names.unpack.path))
    }

    /// While archive mutations are off every rule is reported and nothing is renamed or deleted.
    @Test func containmentOffReconcileRenamesNothing() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let root = fixture.root
        // A directory beside a stale archive (the main session).
        try Data("stale".utf8).write(to: fixture.archive)
        // A retired directory alone, a partial beside a directory, a deleting beside an archive.
        let retiredID = "CCCCCCCC-1111-2222-3333-444444444444"
        try write("x", to: root.appendingPathComponent(".\(retiredID).retired/transcript.jsonl"))
        try write("partial", to: root.appendingPathComponent(".\(siblingID).tar.gz.partial"))
        let deletingID = "DDDDDDDD-1111-2222-3333-444444444444"
        try write("x", to: root.appendingPathComponent(".\(deletingID).deleting/transcript.jsonl"))
        try write("archive", to: root.appendingPathComponent("\(deletingID).tar.gz"))
        let before = try fingerprint(root)

        let reports = withTransaction(mutations: false) {
            Archiver.reconcileSessionsRoot(root, scopes: [:], fallback: .full)
        }
        #expect(reports.values.allSatisfy { $0.applied.isEmpty })
        #expect(reports[retiredID]?.pending == [.restoreRetired])
        #expect(reports[siblingID]?.pending == [.removePartial])
        #expect(reports[deletingID]?.pending == [.finishDeleting])
        #expect(try fingerprint(root) == before)
        #expect(!FileManager.default.fileExists(
            atPath: SessionStorageQuarantineIndex.directory(sessionsRoot: root).path))
    }
}

@Suite("Session storage transaction — real interruptions")
struct SessionStorageInterruptionTests {
    /// SIGKILL the real tar while it is writing the staged extraction.
    @Test func killingTarMidExtractionKeepsTheArchiveAndPublishesNothing() throws {
        let fixture = try makeFixture(bulk: 24 << 20)
        defer { fixture.cleanup() }
        try withTransaction { try Archiver.compress(sessionDir: fixture.dir) }
        let archived = try Data(contentsOf: fixture.archive)
        let bystanders = try Bystanders(fixture.root)
        let expected = try #require(try authoritativeKept(fixture.root))
        // The extraction is staged in the private work directory beside the root, in a directory
        // per operation: `<work>/<operation>/unpack/<id>/claude-home/bulk.bin`. Look at the largest
        // such file across operation directories.
        let workDirectory = try #require(SessionStorageWorkDirectory.url(forSessionsRoot: fixture.root))
        @Sendable func stagedSize() -> Int {
            let operations = (try? FileManager.default.contentsOfDirectory(atPath: workDirectory.path)) ?? []
            return operations.map { operation in
                let staged = workDirectory.appendingPathComponent(
                    "\(operation)/unpack/\(mainID)/claude-home/bulk.bin")
                return ((try? FileManager.default.attributesOfItem(atPath: staged.path))?[.size] as? Int) ?? 0
            }.max() ?? 0
        }
        let killedMidway = Recorder<Bool>()
        let snapshots = Recorder<URL>()
        let hook: Archiver.FaultHook = { point in
            guard case .tarStarted(let pid) = point else { return }
            let deadline = Date().addingTimeInterval(10)
            var size = 0
            while Date() < deadline {
                size = stagedSize()
                if size > 0 { break }
                usleep(500)
            }
            kill(pid, SIGKILL)
            killedMidway.append(size > 0 && size < 24 << 20)
            snapshots.append(try snapshot(fixture.root))
        }
        let unpacked = try withTransaction(hook: hook) { Archiver.ensureUnpacked(sessionDir: fixture.dir) }

        #expect(!unpacked)
        #expect(killedMidway.all == [true])
        #expect(!FileManager.default.fileExists(atPath: fixture.dir.path))
        #expect(try Data(contentsOf: fixture.archive) == archived)
        #expect(entries(fixture.root) == [mainID + ".tar.gz", siblingID, "notes.txt"])
        // The operation has ended: the work directory (which itself stays) holds no operation
        // directory, killed extraction included.
        #expect(entries(workDirectory).isEmpty, "\(entries(workDirectory).sorted())")
        for copy in snapshots.all {
            defer { Archiver.removeCopy(copy.deletingLastPathComponent()) }
            try expectSettled(copy, expected: expected, bystanders: bystanders, "SIGKILLed tar")
        }
        // And the next attempt succeeds, leaving no operation directory either.
        #expect(withTransaction { Archiver.ensureUnpacked(sessionDir: fixture.dir) })
        #expect(try authoritativeKept(fixture.root) == expected)
        #expect(entries(workDirectory).isEmpty, "\(entries(workDirectory).sorted())")
    }

    private static let enospcRoot = ProcessInfo.processInfo.environment["NUCLEIC_ENOSPC_TEST_DIR"]

    private static func freeBytes(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfFileSystem(forPath: url.path))?[.systemFreeSize]
            as? NSNumber)?.intValue ?? 0
    }

    /// A real full disk (a 1-4 MB tmpfs at `NUCLEIC_ENOSPC_TEST_DIR`; Linux, mounted by root):
    /// compress and extraction both fail cleanly and the one copy survives byte-identical.
    @Test(.enabled(if: enospcRoot != nil))
    func realENOSPCDuringCompressAndExtract() throws {
        let mount = URL(fileURLWithPath: try #require(Self.enospcRoot), isDirectory: true)
        let base = mount.appendingPathComponent("enospc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { Archiver.removeCopy(base) }

        // Compress: the directory takes ~45% of what is free, so the archive plus its
        // verification extraction cannot both fit.
        let free = Self.freeBytes(mount)
        let fixture = try makeFixture(root: base, excluded: false, bulk: free * 45 / 100)
        let bystanders = try Bystanders(fixture.root)
        let expected = try #require(try authoritativeKept(fixture.root))
        let before = try fingerprint(fixture.dir)
        #expect(throws: (any Error).self) {
            try withTransaction { try Archiver.compress(sessionDir: fixture.dir) }
        }
        #expect(try fingerprint(fixture.dir) == before)
        #expect(entries(fixture.root) == [mainID, siblingID, "notes.txt"])
        try expectSettled(fixture.root, expected: expected, bystanders: bystanders, "ENOSPC compress")

        // Extract: an archive built elsewhere, then a ballast that leaves less room than it needs.
        let elsewhere = try makeFixture(excluded: false, bulk: free * 45 / 100)
        defer { elsewhere.cleanup() }
        try withTransaction { try Archiver.compress(sessionDir: elsewhere.dir) }
        try FileManager.default.removeItem(at: fixture.dir)
        try FileManager.default.copyItem(at: elsewhere.archive, to: fixture.archive)
        let archived = try Data(contentsOf: fixture.archive)
        let ballast = base.appendingPathComponent("ballast")
        try randomData(max(0, Self.freeBytes(mount) - free * 20 / 100)).write(to: ballast)
        #expect(!withTransaction { Archiver.ensureUnpacked(sessionDir: fixture.dir) })
        #expect(try Data(contentsOf: fixture.archive) == archived)
        #expect(entries(fixture.root) == [mainID + ".tar.gz", siblingID, "notes.txt"])
        try FileManager.default.removeItem(at: ballast)
        #expect(withTransaction { Archiver.ensureUnpacked(sessionDir: fixture.dir) })
    }
}
