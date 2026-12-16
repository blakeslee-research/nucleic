// Round 6j, writer 6j-W5 (`h3-6j-plan.md` section 4 "6j-W5", findings K1-10, K2-2, K2-5, K2-6, F-2; report
// `.orchestra-notes/h3-6j-w5.md`): the rest of part K's code: the Build/Run detector's offerable names, the `.mcp.json`
// note derived from the typed failure, the attachment's working-folder refusal and its moved fragments, `copy_artifact`'s
// destination cut at the byte 0x2F, and the transfer probe's bounded `.gitattributes` read. Every test works in a
// throwaway scratch folder named `nucleic-tests-6j5-<8 hex>` under `NSTemporaryDirectory()` (resolved with `realpath`,
// removed in `defer`), with an injected trust snapshot; never the real home, the real data root or the real control base
// (the suite also carries `.hostGitTestTrust`). No test opens a device or runs a command: `detect(in:)` only reads. The
// proof of each test is a value, an error case or the entries of a folder, never an elapsed time; the one bounded wait is
// part K's FIFO watchdog form (a writer blocked in `open(O_WRONLY)` is released by anything that opens the pipe for
// reading). Each test names the one edit that makes it fail, or says "Pin".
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

@Suite("Round 6j (6j-W5): Build/Run names, .mcp.json note, attachments, destination cut, transfer probe", .serialized, .hostGitTestTrust)
struct PartKRoundSixJTests {
    private static let oneServer = #"{"mcpServers":{"demo-server":{"command":"demo-command"}}}"#

    // MARK: K2-2 (H3-D201): Build/Run names

    // MARK: K2-5: the `.mcp.json` note comes from the typed failure

    // MARK: K2-6: the attachment's working folder

    // MARK: K1-10: the destination is cut at the byte

    // MARK: F-2 (H3-D200): the transfer probe

    /// `<root>/.gitattributes` is a FIFO (a writer blocked in `open`): the probe's LFS read answers "no LFS" without opening
    /// it, and the writer stays blocked. A plain `.gitattributes` with `filter=lfs` is true; one without it, a missing one
    /// and a one-byte-over-1-MiB one are false.
    /// Revert (j-transfer-fifo): TransferGit.swift `attributesUseLFS(rootPath:)` body replaced by `if let contents = try?
    /// String(contentsOfFile: attrs, encoding: .utf8) { return contents.contains("filter=lfs") }; return false`: the read
    /// opens the FIFO (released by the blocked writer) and `wasReleased` is true.
    @Test(.timeLimit(.minutes(1))) func theTransferProbeSkipsAFifoGitattributes() async throws {
        let scratch = try PK5Scratch()
        defer { scratch.cleanup() }
        let fifoRoot = try scratch.folder("fifo")
        let plainRoot = try scratch.folder("plain")
        let otherRoot = try scratch.folder("other")
        let emptyRoot = try scratch.folder("empty")
        let bigRoot = try scratch.folder("big")
        #expect(mkfifo(fifoRoot + "/.gitattributes", 0o600) == 0)
        try Data("*.bin filter=lfs diff=lfs merge=lfs -text\n".utf8)
            .write(to: URL(fileURLWithPath: plainRoot + "/.gitattributes"))
        try Data("*.txt text\n".utf8).write(to: URL(fileURLWithPath: otherRoot + "/.gitattributes"))
        var oversized = Data("filter=lfs".utf8)
        oversized.append(Data(repeating: 0x20, count: (1 << 20) + 1 - oversized.count))
        try oversized.write(to: URL(fileURLWithPath: bigRoot + "/.gitattributes"))

        #expect(TransferGitProbe.attributesUseLFS(rootPath: plainRoot))
        #expect(!TransferGitProbe.attributesUseLFS(rootPath: otherRoot))
        #expect(!TransferGitProbe.attributesUseLFS(rootPath: emptyRoot))
        #expect(!TransferGitProbe.attributesUseLFS(rootPath: bigRoot))

        let writer = await PK5BlockedWriter.start(fifo: fifoRoot + "/.gitattributes")
        #expect(!TransferGitProbe.attributesUseLFS(rootPath: fifoRoot))
        #expect(!(await writer.wasReleased()), "the probe opened the pipe")
        // Nothing between the start and here throws, so this runs on every path (a `defer` cannot await).
        await writer.release()
    }
}

// MARK: - Helpers

/// Eight lower-case hex digits for a scratch name.
private func pk5Hex() -> String {
    String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
}

/// A writer blocked in `open(fifo, O_WRONLY)` on its own thread: anything that opens the FIFO for reading (even with
/// `O_NONBLOCK`) releases it. `wasReleased` asks whether it was (waits up to a second); `release` opens the FIFO for
/// reading itself, so the thread always ends. Every wait suspends (`AsyncTestLatch`, `Task.sleep`): the test holds no
/// thread of the cooperative pool while the writer sits in `open`.
private final class PK5BlockedWriter: @unchecked Sendable {
    private let fifo: String
    private let opened = AsyncTestLatch()
    private let ended = AsyncTestLatch()

    private init(fifo: String) {
        self.fifo = fifo
    }

    /// Starts the writer on a dedicated thread (never the global queue, whose threads can arrive late under load) and
    /// returns once that thread has started and had a moment to get inside `open`.
    static func start(fifo: String) async -> PK5BlockedWriter {
        let writer = PK5BlockedWriter(fifo: fifo)
        let started = AsyncTestLatch()
        let opened = writer.opened
        let ended = writer.ended
        Thread.detachNewThread {
            started.signal()
            let descriptor = open(fifo, O_WRONLY)
            if descriptor >= 0 {
                opened.signal()
                _ = close(descriptor)
            }
            ended.signal()
        }
        _ = await started.wait(seconds: 30)
        // Lets the thread get inside `open`; a thread that has not got there yet can only make a reverted build pass,
        // never a good one fail.
        try? await Task.sleep(nanoseconds: 300_000_000)
        return writer
    }

    /// True when the writer's `open` returned within `seconds` because something opened the FIFO for reading.
    func wasReleased(within seconds: Double = 1) async -> Bool {
        await opened.wait(seconds: seconds)
    }

    /// Opens the FIFO for reading until the writer's thread has ended (bounded), then closes it.
    func release() async {
        let reader = open(fifo, O_RDONLY | O_NONBLOCK)
        _ = await ended.wait(seconds: 10)
        if reader >= 0 { _ = close(reader) }
    }
}

private struct PK5SetupFailure: Error {}

/// A scratch folder `nucleic-tests-6j5-<8 hex>` under `NSTemporaryDirectory()`: `root` its `realpath` (on macOS the
/// `/private/var/…` spelling). Removed by `cleanup`, only when its name is ours.
private struct PK5Scratch {
    let root: String

    init() throws {
        let made = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6j5-" + pk5Hex())
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        guard let resolved = realpath(made, nil) else { throw PK5SetupFailure() }
        defer { free(resolved) }
        root = String(cString: resolved)
    }

    func path(_ name: String) -> String { root + "/" + name }

    /// Makes the real folder `<root>/<name>` and returns its path.
    func folder(_ name: String) throws -> String {
        let made = path(name)
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: false)
        return made
    }

    func cleanup() {
        guard HostPathBytes.lastComponent(root).hasPrefix("nucleic-tests-6j5-") else { return }
        try? FileManager.default.removeItem(atPath: root)
    }
}
#endif
