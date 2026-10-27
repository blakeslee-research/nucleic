import Foundation
import Testing

@testable import HydrangeaCore

#if !os(Windows)

/// `HydrangeaDurableFileWriter`: each step is checked, each failure is classified by what it
/// proves about the destination, and a process killed at any step leaves old-or-new, never a mix.
@Suite("Hydrangea durable file writer")
struct HydrangeaDurableFileWriterTests {
    typealias Writer = HydrangeaDurableFileWriter
    typealias Stage = Writer.Stage

    // MARK: - Instrumented syscall seam

    final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        private var counts: [String: Int] = [:]
        private var fileFD: Int32 = -1
        private var tempCreated = false
        private var interrupted: Set<String> = []

        func record(_ op: String) -> Int {
            lock.lock(); defer { lock.unlock() }
            events.append(op)
            counts[op, default: 0] += 1
            return counts[op]!
        }
        func count(_ op: String) -> Int { lock.lock(); defer { lock.unlock() }; return counts[op] ?? 0 }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return events }

        func noteTempCreated(_ fd: Int32) { lock.lock(); tempCreated = true; fileFD = fd; lock.unlock() }
        func noteFileClosed() { lock.lock(); fileFD = -1; lock.unlock() }
        var phasePrefix: String { lock.lock(); defer { lock.unlock() }; return tempCreated ? "" : "newDir." }
        func isFileFD(_ fd: Int32) -> Bool { lock.lock(); defer { lock.unlock() }; return fd == fileFD }
        func firstTime(_ key: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return interrupted.insert(key).inserted
        }
    }

    struct Faults: Sendable {
        /// Operation name → errno to fail with instead of (or, for `close`, after) the real call.
        var fail: [String: Int32] = [:]
        /// Operations whose first call returns EINTR without doing anything.
        var interruptOnce: Set<String> = []
        var maxWriteChunk: Int?
        var zeroWrite = false
        /// Complete the real rename, then report EINTR once.
        var renameCompletesThenInterrupts = false
        /// Runs before the real call of an operation, with its 1-based occurrence number.
        var before: (@Sendable (_ op: String, _ nth: Int) -> Void)?
    }

    /// Operation names: `createTemp`, `write`, `syncFile`, `closeFile`, `rename`, `openDirectory`,
    /// `syncDirectory`, `closeDirectory`, `unlink`, `makeDirectory`; the directory ops issued
    /// before the temp exists (syncing a freshly created ancestor's parent) are `newDir.`-prefixed.
    static func instrumented(_ trace: Trace, _ faults: Faults = Faults()) -> Writer.IO {
        let real = Writer.IO.system
        @Sendable func gate(_ op: String) -> Writer.SyscallResult? {
            let nth = trace.record(op)
            faults.before?(op, nth)
            if faults.interruptOnce.contains(op), trace.firstTime(op) { return .fail(EINTR) }
            if let code = faults.fail[op] { return .fail(code) }
            return nil
        }
        var io = real
        io.makeDirectory = { path in gate("makeDirectory") ?? real.makeDirectory(path) }
        io.createExclusive = { path, mode in
            if let stopped = gate("createTemp") { return stopped }
            let result = real.createExclusive(path, mode)
            if result.succeeded { trace.noteTempCreated(Int32(result.value)) }
            return result
        }
        io.write = { fd, bytes in
            if let stopped = gate("write") { return stopped }
            if faults.zeroWrite { return .ok(0) }
            let limited = faults.maxWriteChunk.map { min($0, bytes.count) } ?? bytes.count
            return real.write(fd, UnsafeRawBufferPointer(rebasing: bytes[0..<limited]))
        }
        io.syncFile = { fd in gate("syncFile") ?? real.syncFile(fd) }
        io.close = { fd in
            let op = trace.isFileFD(fd) ? "closeFile" : trace.phasePrefix + "closeDirectory"
            // The kernel hands the closed number to the next open (the parent directory).
            if op == "closeFile" { trace.noteFileClosed() }
            let stopped = gate(op)
            // Always release the real descriptor so injected failures cannot leak it.
            let result = real.close(fd)
            return stopped ?? result
        }
        io.rename = { from, to in
            if let stopped = gate("rename") { return stopped }
            let result = real.rename(from, to)
            if faults.renameCompletesThenInterrupts, trace.firstTime("renameEINTR") {
                return .fail(EINTR)
            }
            return result
        }
        io.openDirectory = { path in
            gate(trace.phasePrefix + "openDirectory") ?? real.openDirectory(path)
        }
        io.syncDirectory = { fd in
            gate(trace.phasePrefix + "syncDirectory") ?? real.syncDirectory(fd)
        }
        io.unlink = { path in gate("unlink") ?? real.unlink(path) }
        return io
    }

    // MARK: - Fixtures

    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-durable-writer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func tempLeftovers(in dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasPrefix(".tmp-") }
    }

    private let oldBytes = Data("old-content".utf8)
    private let newBytes = Data("new-content-that-is-longer".utf8)

    // MARK: - Happy path

    @Test func replacesAndLeavesNoTemp() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("file")
        try oldBytes.write(to: url)
        let trace = Trace()
        let receipt = try Writer.write(newBytes, to: url, io: Self.instrumented(trace))
        #expect(try Data(contentsOf: url) == newBytes)
        #expect(tempLeftovers(in: dir).isEmpty)
        #expect(receipt.guarantee == .powerLossDurable)
        // The order is the contract: file fsync before the (single) close, rename, then parent.
        #expect(trace.all == [
            "createTemp", "write", "syncFile", "closeFile", "rename",
            "openDirectory", "syncDirectory", "closeDirectory",
        ])
    }

    @Test func createsNewFileAndEmptyPayload() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("empty")
        try Writer.write(Data(), to: url)
        #expect(try Data(contentsOf: url).isEmpty)
    }

    @Test func newDirectoryChainSyncsEachCreatedAncestorsParent() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("a/b/c/file")
        let trace = Trace()
        try Writer.write(newBytes, to: url, io: Self.instrumented(trace))
        #expect(try Data(contentsOf: url) == newBytes)
        #expect(trace.count("makeDirectory") == 3)
        #expect(trace.count("newDir.openDirectory") == 3)
        #expect(trace.count("newDir.syncDirectory") == 3)
        #expect(trace.count("newDir.closeDirectory") == 3)
        #expect(trace.count("syncDirectory") == 1)
    }

    @Test func existingDirectoryDoesNotCreateAnything() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let trace = Trace()
        try Writer.write(newBytes, to: dir.appendingPathComponent("f"), io: Self.instrumented(trace))
        #expect(trace.count("makeDirectory") == 0)
    }

    // MARK: - Fault injection at every step

    struct Case: Sendable {
        let op: String
        let errno: Int32
        let stage: Stage
        let outcome: Writer.Outcome
        let destinationIsNew: Bool
    }

    static let cases: [Case] = [
        Case(op: "createTemp", errno: EACCES, stage: .createTemp, outcome: .destinationUnchanged, destinationIsNew: false),
        Case(op: "write", errno: ENOSPC, stage: .write, outcome: .destinationUnchanged, destinationIsNew: false),
        Case(op: "syncFile", errno: EIO, stage: .syncFile, outcome: .destinationUnchanged, destinationIsNew: false),
        Case(op: "closeFile", errno: EDQUOT, stage: .closeFile, outcome: .destinationUnchanged, destinationIsNew: false),
        Case(op: "rename", errno: EXDEV, stage: .rename, outcome: .destinationUnchanged, destinationIsNew: false),
        Case(op: "openDirectory", errno: EMFILE, stage: .openDirectory, outcome: .publishedDurabilityUncertain, destinationIsNew: true),
        Case(op: "syncDirectory", errno: EIO, stage: .syncDirectory, outcome: .publishedDurabilityUncertain, destinationIsNew: true),
        Case(op: "closeDirectory", errno: EIO, stage: .closeDirectory, outcome: .publishedDurabilityUncertain, destinationIsNew: true),
    ]

    @Test(arguments: HydrangeaDurableFileWriterTests.cases)
    func failureAtEachStepHasExactOutcome(_ c: Case) throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("file")
        try oldBytes.write(to: url)
        let trace = Trace()
        var faults = Faults()
        faults.fail[c.op] = c.errno

        do {
            try Writer.write(newBytes, to: url, io: Self.instrumented(trace, faults))
            Issue.record("expected \(c.op) failure")
        } catch let failure as Writer.Failure {
            #expect(failure.stage == c.stage)
            #expect(failure.errnoValue == c.errno)
            #expect(failure.outcome == c.outcome)
            #expect(failure.leftoverTempErrno == nil)
        }
        #expect(try Data(contentsOf: url) == (c.destinationIsNew ? newBytes : oldBytes))
        // Pre-rename: our temp is gone. Post-rename: it was renamed away. Either way, none left.
        #expect(tempLeftovers(in: dir).isEmpty)
        // No rollback after publication: nothing was rewritten to restore the old content.
        if c.destinationIsNew { #expect(trace.count("rename") == 1) }
        // The descriptor was released exactly once, never re-closed (close is not retried).
        #expect(trace.count("closeFile") <= 1)
    }

    @Test func failureOnFreshDestinationLeavesItAbsent() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("fresh")
        var faults = Faults(); faults.fail["syncFile"] = EIO
        #expect(throws: Writer.Failure.self) {
            try Writer.write(newBytes, to: url, io: Self.instrumented(Trace(), faults))
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(tempLeftovers(in: dir).isEmpty)
    }

    @Test func newDirectoryStepFailuresArePreRenameAndTyped() throws {
        for (op, stage, code) in [
            ("makeDirectory", Stage.createDirectory, EACCES),
            ("newDir.openDirectory", Stage.syncNewDirectoryParent, EMFILE),
            ("newDir.syncDirectory", Stage.syncNewDirectoryParent, EIO),
            ("newDir.closeDirectory", Stage.syncNewDirectoryParent, EIO),
        ] {
            let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent("n/file")
            var faults = Faults(); faults.fail[op] = code
            do {
                try Writer.write(newBytes, to: url, io: Self.instrumented(Trace(), faults))
                Issue.record("expected \(op) failure")
            } catch let failure as Writer.Failure {
                #expect(failure.stage == stage)
                #expect(failure.errnoValue == code)
                #expect(failure.outcome == .destinationUnchanged)
            }
            #expect(!FileManager.default.fileExists(atPath: url.path))
            #expect(tempLeftovers(in: dir).isEmpty)
        }
    }

    @Test func persistentTempCollisionIsBoundedAndReported() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("file")
        let trace = Trace()
        var faults = Faults()
        faults.fail["createTemp"] = EEXIST
        // Persistent EEXIST exhausts the bounded retries and is reported, not looped on.
        do {
            try Writer.write(newBytes, to: url, io: Self.instrumented(trace, faults))
            Issue.record("expected createTemp failure")
        } catch let failure as Writer.Failure {
            #expect(failure.stage == .createTemp && failure.errnoValue == EEXIST)
        }
        #expect(trace.count("createTemp") == 8)
    }

    @Test func errnoSurvivesFailedCleanup() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("file")
        try oldBytes.write(to: url)
        var faults = Faults()
        faults.fail["write"] = ENOSPC
        faults.fail["unlink"] = EPERM
        do {
            try Writer.write(newBytes, to: url, io: Self.instrumented(Trace(), faults))
            Issue.record("expected failure")
        } catch let failure as Writer.Failure {
            #expect(failure.errnoValue == ENOSPC, "cleanup's errno must not replace the cause")
            #expect(failure.leftoverTempErrno == EPERM)
        }
        #expect(try Data(contentsOf: url) == oldBytes)
        // The un-unlinkable temp is the only residue, and it is ours.
        #expect(tempLeftovers(in: dir).count == 1)
    }

    @Test func cleanupRemovesOnlyItsOwnTemp() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let other = dir.appendingPathComponent(".tmp-someone-elses")
        try Data("theirs".utf8).write(to: other)
        var faults = Faults(); faults.fail["write"] = EIO
        #expect(throws: Writer.Failure.self) {
            try Writer.write(newBytes, to: dir.appendingPathComponent("f"),
                             io: Self.instrumented(Trace(), faults))
        }
        #expect(try Data(contentsOf: other) == Data("theirs".utf8))
        #expect(tempLeftovers(in: dir) == [".tmp-someone-elses"])
    }

    @Test func nonDirectoryAncestorIsTypedAndPreRename() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let blocker = dir.appendingPathComponent("blocker")
        try oldBytes.write(to: blocker)
        do {
            try Writer.write(newBytes, to: blocker.appendingPathComponent("file"))
            Issue.record("expected failure")
        } catch let failure as Writer.Failure {
            #expect(failure.stage == .createDirectory)
            #expect(failure.errnoValue == ENOTDIR)
            #expect(failure.outcome == .destinationUnchanged)
        }
        #expect(try Data(contentsOf: blocker) == oldBytes)
    }

    // MARK: - EINTR and short writes

    @Test func shortWritesAreCompleted() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("file")
        let payload = Data((0..<10_000).map { UInt8($0 % 251) })
        var faults = Faults(); faults.maxWriteChunk = 7
        let trace = Trace()
        try Writer.write(payload, to: url, io: Self.instrumented(trace, faults))
        #expect(try Data(contentsOf: url) == payload)
        #expect(trace.count("write") > 1000)
    }

    @Test func zeroProgressWriteIsAnErrorNotATruncation() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("file")
        try oldBytes.write(to: url)
        var faults = Faults(); faults.zeroWrite = true
        do {
            try Writer.write(newBytes, to: url, io: Self.instrumented(Trace(), faults))
            Issue.record("expected failure")
        } catch let failure as Writer.Failure {
            #expect(failure.stage == .write && failure.errnoValue == EIO)
            #expect(failure.outcome == .destinationUnchanged)
        }
        #expect(try Data(contentsOf: url) == oldBytes)
    }

    @Test func interruptedCallsAreRetriedExceptClose() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("file")
        var faults = Faults()
        faults.interruptOnce = ["createTemp", "write", "syncFile", "openDirectory", "syncDirectory"]
        let trace = Trace()
        let receipt = try Writer.write(newBytes, to: url, io: Self.instrumented(trace, faults))
        #expect(receipt.guarantee == .powerLossDurable)
        #expect(try Data(contentsOf: url) == newBytes)
        for op in faults.interruptOnce { #expect(trace.count(op) == 2, "\(op) retried once") }
    }

    @Test func interruptedCloseIsNeverRetriedAndCountsAsClosed() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("file")
        var faults = Faults(); faults.fail["closeFile"] = EINTR; faults.fail["closeDirectory"] = EINTR
        let trace = Trace()
        try Writer.write(newBytes, to: url, io: Self.instrumented(trace, faults))
        #expect(try Data(contentsOf: url) == newBytes)
        #expect(trace.count("closeFile") == 1)
        #expect(trace.count("closeDirectory") == 1)
    }

    @Test func renameCompletedThenInterruptedIsSuccess() throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("file")
        try oldBytes.write(to: url)
        var faults = Faults(); faults.renameCompletesThenInterrupts = true
        let trace = Trace()
        try Writer.write(newBytes, to: url, io: Self.instrumented(trace, faults))
        #expect(try Data(contentsOf: url) == newBytes)
        #expect(trace.count("rename") == 2)  // the retry saw ENOENT and recognised completion
        #expect(tempLeftovers(in: dir).isEmpty)
    }

    @Test func unsupportedDirectorySyncDowngradesTheGuaranteeOnly() throws {
        for code in [EINVAL, ENOTSUP, ENOSYS] {
            let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent("file")
            var faults = Faults(); faults.fail["syncDirectory"] = code
            let receipt = try Writer.write(newBytes, to: url, io: Self.instrumented(Trace(), faults))
            #expect(receipt.guarantee == .processDeathAtomicOnly)
            #expect(try Data(contentsOf: url) == newBytes)
        }
    }

    // MARK: - Shard store propagation

    @Test func shardStorePropagatesTheTypedFailure() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let project = UUID()
        // The project's `objects` path is a regular file, so the blob's fan-out dir cannot exist.
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try Data("not a dir".utf8).write(to: projectDir.appendingPathComponent("objects"))
        let store = HydrangeaShardStore(root: root, keyProvider: { _ in nil })
        let ciphertext = Data("payload".utf8)
        do {
            try await store.putShard(
                ciphertext: ciphertext, expectedID: HydrangeaCrypto.blobID(ciphertext),
                projectUUID: project)
            Issue.record("expected failure")
        } catch let failure as Writer.Failure {
            #expect(failure.outcome == .destinationUnchanged)
            #expect(failure.errnoValue == ENOTDIR)
        }
    }

    // MARK: - Subprocess kills at crash boundaries

    private static let childRootKey = "HYDRANGEA_DURABLE_WRITER_CHILD_ROOT"
    private static let childOpKey = "HYDRANGEA_DURABLE_WRITER_CHILD_OP"
    private static let childNthKey = "HYDRANGEA_DURABLE_WRITER_CHILD_NTH"
    private static let childBytes = Data(repeating: 0xAB, count: 512 * 1024)

    /// Child half: SIGKILLs itself immediately before the named syscall. Inert in a normal run.
    @Test func crashChildEntry() throws {
        let env = ProcessInfo.processInfo.environment
        guard let root = env[Self.childRootKey], let op = env[Self.childOpKey],
              let nth = env[Self.childNthKey].flatMap(Int.init) else { return }
        var faults = Faults()
        faults.maxWriteChunk = 64 * 1024
        faults.before = { name, count in
            guard name == op && count == nth else { return }
            kill(getpid(), SIGKILL)
            // `kill(getpid(), …)` is process-directed: Darwin may deliver it on another thread, so
            // this thread can run on into the syscall before the kill lands (the rename then
            // publishes and the harness sees the new file). Park until the kill takes effect.
            while true { pause() }
        }
        try Writer.write(
            Self.childBytes, to: URL(fileURLWithPath: root).appendingPathComponent("file"),
            io: Self.instrumented(Trace(), faults))
    }

    struct Boundary: Sendable {
        let op: String
        let nth: Int
        let destinationIsNew: Bool
    }

    static let boundaries: [Boundary] = [
        Boundary(op: "createTemp", nth: 1, destinationIsNew: false),
        Boundary(op: "write", nth: 1, destinationIsNew: false),
        Boundary(op: "write", nth: 4, destinationIsNew: false),  // mid-payload
        Boundary(op: "syncFile", nth: 1, destinationIsNew: false),
        Boundary(op: "closeFile", nth: 1, destinationIsNew: false),
        Boundary(op: "rename", nth: 1, destinationIsNew: false),
        Boundary(op: "openDirectory", nth: 1, destinationIsNew: true),  // just after rename
        Boundary(op: "syncDirectory", nth: 1, destinationIsNew: true),
        Boundary(op: "closeDirectory", nth: 1, destinationIsNew: true),
    ]

    @Test(arguments: HydrangeaDurableFileWriterTests.boundaries)
    func killedProcessLeavesOldOrNewNeverAMix(_ boundary: Boundary) throws {
        let dir = try scratch(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("file")
        try oldBytes.write(to: url)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = try Self.childArguments(filter: "crashChildEntry")
        var environment = ProcessInfo.processInfo.environment
        environment[Self.childRootKey] = dir.path
        environment[Self.childOpKey] = boundary.op
        environment[Self.childNthKey] = String(boundary.nth)
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()

        #expect(process.terminationReason == .uncaughtSignal, "child must die at \(boundary.op)")
        #expect(process.terminationStatus == SIGKILL)

        let onDisk = try Data(contentsOf: url)
        #expect(onDisk == oldBytes || onDisk == Self.childBytes, "never a partial/mixed file")
        #expect(onDisk == (boundary.destinationIsNew ? Self.childBytes : oldBytes))
        // Post-rename the temp no longer exists; a pre-rename kill may strand one, never under
        // the destination name.
        if boundary.destinationIsNew { #expect(tempLeftovers(in: dir).isEmpty) }
    }

    /// See `HydrangeaProjectKeyBundleStoreTests.childArguments`: on Darwin the host binary needs
    /// the bundle path; on Linux arguments[0] is the test executable itself.
    private static func childArguments(filter: String) throws -> [String] {
        #if canImport(Darwin)
        let arguments = CommandLine.arguments
        var bundle: String?
        if let flag = arguments.firstIndex(of: "--test-bundle-path"),
           arguments.index(after: flag) < arguments.endIndex {
            bundle = arguments[arguments.index(after: flag)]
        } else {
            bundle = Bundle.allBundles.first { $0.bundlePath.hasSuffix(".xctest") }?.bundlePath
        }
        guard let bundlePath = bundle else {
            throw NSError(domain: "HydrangeaDurableFileWriterTests.ChildLaunch", code: Int(ENOENT))
        }
        return ["--test-bundle-path", bundlePath, "--testing-library", "swift-testing",
                "--filter", filter]
        #else
        return ["--filter", filter, "--testing-library", "swift-testing"]
        #endif
    }
}

#endif
