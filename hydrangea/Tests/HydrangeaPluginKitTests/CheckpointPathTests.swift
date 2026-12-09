import Foundation
import Testing

@testable import HydrangeaPluginKit

/// OPT-0.9: the shared check on a checkpoint's relative path (`CheckpointPath`), judged on bytes.
@Suite struct CheckpointPathTests {
    private static func ok(
        _ path: String, _ first: [String] = ["projects"], min: Int = 1, max: Int = 16
    ) -> Bool {
        CheckpointPath.isValid(
            path, allowedFirstComponents: first, minComponents: min, maxComponents: max)
    }

    @Test func traversalPathIsRefused() {
        for refused in [
            "projects/../../.ssh/id_ed25519", "/abs", "/projects/x", "projects//x", "projects/x/",
            "projects/./x", "projects/x/..", "projects/x\u{0}y", "projects/x\\y", "", "/",
            "projects/..\u{301}/../x", "projects/x\u{600}/../../x",
        ] {
            #expect(!Self.ok(refused), "accepted \(refused.debugDescription)")
        }
        for accepted in ["projects", "projects/a", "projects/-Users-me-work/id.jsonl", "projects/.hidden/x", "projects/a\u{301}b/c"] {
            #expect(Self.ok(accepted), "refused \(accepted.debugDescription)")
        }
    }

    @Test func theFirstComponentAndTheCountsAreBounded() {
        #expect(Self.ok("sessions/2026/12/08/f.jsonl", ["sessions"]))
        #expect(!Self.ok("sessions/2026/12/08/f.jsonl", ["projects"]))
        #expect(Self.ok("sessions/x", ["projects", "sessions"]))
        #expect(!Self.ok("Projects/x"))  // byte-exact, no case folding
        #expect(!Self.ok("projects2/x"))
        #expect(!Self.ok("projects/x", min: 3))
        #expect(Self.ok("projects/x/y", min: 3))
        #expect(Self.ok("a/b/c", ["a"], max: 3))
        #expect(!Self.ok("a/b/c/d", ["a"], max: 3))
        #expect(!Self.ok("projects/" + String(repeating: "a", count: CheckpointPath.maxBytes)))
        #expect(CheckpointPath.validated("projects/a/b", allowedFirstComponents: ["projects"]) == "projects/a/b")
        #expect(CheckpointPath.validated("/projects/a", allowedFirstComponents: ["projects"]) == nil)
    }

    /// OPT-0.9 fix round 1 (9-4): a control byte in any name never reaches an error text or a log line.
    @Test func controlBytesInANameAreRefused() {
        for refused in [
            "projects/x\ny.jsonl", "projects/x\r/y", "projects/\u{1B}[2J/y", "projects/x\u{7F}/y", "projects/x\u{1}",
            "projects/x\ty", "projects/a/b\u{1F}",
        ] {
            #expect(!Self.ok(refused), "accepted \(refused.debugDescription)")
        }
        // Printable non-ASCII stays a legal name.
        #expect(Self.ok("projects/é/日本.jsonl"))
    }
}

/// OPT-0.9 fix round 1 (9-1): `CheckpointFile`, the one way a plugin opens a checkpoint's file. Every test works in
/// its own folder under the temporary directory and removes it.
@Suite struct CheckpointFileTests {
    private static let relative = "projects/-tmp-work/session.jsonl"

    /// A scratch folder holding `home/` (the session home) and `outside/` (a place a planted link can point to).
    private struct Scratch {
        let root: URL
        var home: URL { root.appendingPathComponent("home", isDirectory: true) }
        var outside: URL { root.appendingPathComponent("outside", isDirectory: true) }
        var path: String { home.path + "/" + CheckpointFileTests.relative }

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("checkpoint-file-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            try Data("outside the home\n".utf8).write(to: outside.appendingPathComponent("target.jsonl"))
        }

        func makeParent() throws {
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private static func at(_ scratch: Scratch) -> CheckpointFile.Opening {
        CheckpointFile.at(path: scratch.path, relativePath: relative)
    }

    private static func isRefused(_ opening: CheckpointFile.Opening) -> Bool {
        if case .refused = opening { return true }
        return false
    }

    @Test func aRegularFileBelowTheHomeIsOpenedAndRead() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeParent()
        let content = Data((0..<200_000).map { UInt8($0 % 251) })  // more than one 64 KiB chunk
        try content.write(to: URL(fileURLWithPath: scratch.path))
        guard case .opened(let file) = Self.at(scratch) else {
            Issue.record("a regular file was not opened")
            return
        }
        #expect(file.size == UInt64(content.count))
        #expect(file.bytes(firstBytes: file.size) == content)
        #expect(file.bytes(firstBytes: 70_000) == content.prefix(70_000))
        var seen = 0
        #expect(file.forEachChunk(firstBytes: 150_000) { seen += $0.count })
        #expect(seen == 150_000)
        // More than the file holds, or more than the bound: nothing is read.
        var gave = 0
        #expect(!file.forEachChunk(firstBytes: file.size + 1) { gave += $0.count })
        #expect(gave == 0)
        #expect(file.bytes(firstBytes: file.size + 1) == nil)
        #expect(file.bytes(firstBytes: file.size, limit: content.count - 1) == nil)
        #expect(file.bytes(firstBytes: file.size, limit: content.count) == content)
    }

    @Test func aFileNotThereIsAbsentNotRefused() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        if case .absent = Self.at(scratch) {} else { Issue.record("a missing parent was not absent") }
        try scratch.makeParent()
        if case .absent = Self.at(scratch) {} else { Issue.record("a missing file was not absent") }
    }

    @Test func aLinkAsTheLastComponentIsRefusedEvenToAFileOutsideTheHome() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeParent()
        try FileManager.default.createSymbolicLink(
            atPath: scratch.path, withDestinationPath: scratch.outside.appendingPathComponent("target.jsonl").path)
        #expect(Self.isRefused(Self.at(scratch)))
        // A link to a device that never ends, and one that points nowhere, are refused the same way.
        try FileManager.default.removeItem(atPath: scratch.path)
        try FileManager.default.createSymbolicLink(atPath: scratch.path, withDestinationPath: "/dev/zero")
        #expect(Self.isRefused(Self.at(scratch)))
        try FileManager.default.removeItem(atPath: scratch.path)
        try FileManager.default.createSymbolicLink(atPath: scratch.path, withDestinationPath: "/nonexistent-target")
        #expect(Self.isRefused(Self.at(scratch)))
    }

    @Test func aLinkInAParentComponentPointingOutsideIsRefused() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        // home/projects/-tmp-work is a link to outside/, where session.jsonl is a plain file.
        try FileManager.default.createDirectory(
            at: scratch.home.appendingPathComponent("projects", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: scratch.home.path + "/projects/-tmp-work", withDestinationPath: scratch.outside.path)
        try Data("outside\n".utf8).write(to: scratch.outside.appendingPathComponent("session.jsonl"))
        #expect(FileManager.default.fileExists(atPath: scratch.path))  // the plain path would have read it
        #expect(Self.isRefused(Self.at(scratch)))
    }

    @Test func aLinkInAParentThatStaysInsideTheHomeIsAccepted() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        // home/projects is a link to home/real: a dotfiles-style layout, still inside the home.
        try FileManager.default.createDirectory(
            at: scratch.home.appendingPathComponent("real/-tmp-work", isDirectory: true),
            withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: scratch.home.path + "/projects", withDestinationPath: scratch.home.path + "/real")
        try Data("x\n".utf8).write(to: URL(fileURLWithPath: scratch.path))
        if case .opened = Self.at(scratch) {} else { Issue.record("a link that stays in the home was refused") }
    }

    @Test func aDirectoryAtTheNameIsRefused() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try FileManager.default.createDirectory(atPath: scratch.path, withIntermediateDirectories: true)
        #expect(Self.isRefused(Self.at(scratch)))
    }

    @Test func aFIFOAtTheNameReturnsAtOnceAndIsRefused() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeParent()
        #expect(mkfifo(scratch.path, 0o600) == 0)
        // A watchdog of its own: if `O_NONBLOCK` ever regresses, the open below waits for a writer that never
        // comes, and neither a time check after it nor a `.timeLimit` (which cannot interrupt a thread blocked
        // in `open(2)`) would end the test run. After 5 s the watchdog opens the FIFO for writing without
        // blocking, which releases a reader blocked in its open; the time check then fails the test. With the
        // open as it should be, nothing is blocked, the watchdog sees `finished` and ends without opening.
        let finished = Finished()
        let fifo = scratch.path
        let watchdog = Thread {
            for _ in 0..<50 {
                if finished.isSet { return }
                Thread.sleep(forTimeInterval: 0.1)
            }
            if finished.isSet { return }
            let writer = open(fifo, O_WRONLY | O_NONBLOCK)
            if writer >= 0 { _ = close(writer) }
        }
        watchdog.start()
        let started = Date()
        let opening = Self.at(scratch)  // would block for ever if the open waited for a writer
        finished.set()
        #expect(Self.isRefused(opening))
        #expect(Date().timeIntervalSince(started) < 5)
    }

    /// One flag a watchdog thread polls.
    private final class Finished: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    /// OPT-0.9 fix round 2 (P2-4): a path that does not end in the checkpoint's `relativePath` means the caller and
    /// the checkpoint disagree about the layout, so the home is unknown: refused, not read without containment.
    @Test func aPathNotEndingInTheRelativePathIsRefused() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeParent()
        try Data("x\n".utf8).write(to: URL(fileURLWithPath: scratch.path))
        // The file is there and is plain: opened when the relative path is the one it ends in, or none is given...
        if case .opened = CheckpointFile.at(path: scratch.path, relativePath: Self.relative) {
        } else {
            Issue.record("a matching relative path was refused")
        }
        if case .opened = CheckpointFile.at(path: scratch.path, relativePath: nil) {
        } else {
            Issue.record("no relative path was refused")
        }
        // ...and refused when it names another layout, or is longer than the whole path.
        #expect(Self.isRefused(CheckpointFile.at(path: scratch.path, relativePath: "projects/-tmp-work/other.jsonl")))
        #expect(Self.isRefused(CheckpointFile.at(path: scratch.path, relativePath: "elsewhere/" + Self.relative)))
        #expect(Self.isRefused(CheckpointFile.at(path: scratch.path, relativePath: scratch.path)))
    }
}
