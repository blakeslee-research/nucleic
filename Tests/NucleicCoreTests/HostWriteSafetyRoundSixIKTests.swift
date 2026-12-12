// Round 6i, part K, writer K-W0 (`h3-6i-partk-plan.md` section 3 and section 5 "K-W0"; report
// `.orchestra-notes/h3-6i-partk-w0.md`): the shared host-write helpers of `HostWriteSafety.swift` and part K's texts.
// Every test works in a throwaway scratch folder named `nucleic-tests-6ik0-<8 hex>` under `NSTemporaryDirectory()`
// (resolved with `realpath`, removed in `defer`), with an injected trust snapshot; never the real home, the real data root
// or the real control base (the suite also carries `.hostGitTestTrust`, which installs the process guards and a scratch
// data root). The proof of each test is a value, an error case or the entries of a folder, never the elapsed time; the one
// bounded wait is part K's FIFO watchdog (section 5). Each test names the one edit that makes it fail, or says "Pin".
#if DEBUG && !os(Windows)
import Foundation
import Synchronization
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore
@_spi(HostSafety) import HydrangeaHostSafety

@Suite("Round 6i (part K, K-W0): host-write helpers and texts", .serialized, .hostGitTestTrust)
struct HostWriteSafetyRoundSixIKTests {
    // MARK: (a) AgentWritableFolders

    // MARK: (b) HeldFolders

    /// `HeldFolders.open` refuses a link below a root (`.notPlain`), answers `.missing` for a missing folder without
    /// `creatingMode`, and makes and holds it with one (its identity is the folder's `stat`); the child forms refuse the
    /// link the same way and make or open real folders. Pin.
    @Test func heldFolderOpenRefusesALinkBelowARoot() throws {
        let scratch = try IKScratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let outside = try scratch.folder("outside")
        try FileManager.default.createSymbolicLink(atPath: agent + "/w", withDestinationPath: outside)
        let trust = ikTrust([agent])
        try HostGitTrust.$override.withValue(trust) {
            #expect(ikFailure { try HeldFolders.open(agent + "/w", trust: trust) } == .notPlain)
            #expect(ikFailure { try HeldFolders.open(agent + "/w/below", creatingMode: 0o755, trust: trust) } == .notPlain)
            #expect(ikFailure { try HeldFolders.open(agent + "/missing", trust: trust) } == .missing)
            #expect(ikKind(agent + "/missing") == nil)
            #expect(ikFailure { try HeldFolders.open("relative/x", trust: trust) } == .notPlain)

            let made = try HeldFolders.open(agent + "/made/deeper", creatingMode: 0o755, trust: trust)
            #expect(HostPathBytes.same(made.path, agent + "/made/deeper"))
            #expect(ikKind(agent + "/made/deeper") == S_IFDIR)
            #expect(made.identity == ikIdentity(agent + "/made/deeper"))

            let held = try HeldFolders.open(agent, trust: trust)
            #expect(held.identity == ikIdentity(agent))
            #expect(ikFailure { try HeldFolders.openOrMakeChild(named: "w", in: held) } == .notPlain)
            #expect(ikFailure { try HeldFolders.openOrMakeChild(named: "..", in: held) } == .notPlain)
            #expect(ikFailure { try HeldFolders.openChild(named: "w", in: held) } == .notPlain)
            #expect(ikFailure { try HeldFolders.openChild(named: "nope", in: held) } == .missing)
            let kid = try HeldFolders.openOrMakeChild(named: "kid", in: held)
            #expect(HostPathBytes.same(kid.path, agent + "/kid"))
            #expect(kid.identity == ikIdentity(agent + "/kid"))
            let again = try HeldFolders.openChild(named: "kid", in: held)
            #expect(again.identity == kid.identity)
            #expect(try FileManager.default.contentsOfDirectory(atPath: outside).isEmpty, "made through the link")
        }
    }

    // MARK: (c) HeldFolderFiles and OpenedSourceFile

    /// A dangling link, a FIFO and a file already at the name: each create throws `.exists`; the link is still a link
    /// and its target was not created, the file is unchanged, no temporary entry is left. A new name is created with the
    /// contents and the exact mode (`fchmod`, not narrowed by the umask).
    /// Revert (k-excl): HostWriteSafety.swift `HeldFolderFiles.create`, step 5's `HostGitDescriptorFiles.renameExclusive(
    /// named: temporary, in: folder.descriptor, to: name, in: folder.descriptor)` replaced by
    /// `renameat(folder.descriptor, temporary, folder.descriptor, name)`: the link, the FIFO and the file are replaced.
    @Test func aCreateNeverReplacesAnEntry() throws {
        let scratch = try IKScratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let outside = try scratch.folder("outside")
        try FileManager.default.createSymbolicLink(atPath: agent + "/n1", withDestinationPath: outside + "/n1-target")
        #expect(mkfifo(agent + "/n2", 0o600) == 0)
        try Data("keep".utf8).write(to: URL(fileURLWithPath: agent + "/n3"))
        let trust = ikTrust([agent])
        try HostGitTrust.$override.withValue(trust) {
            let held = try HeldFolders.open(agent, trust: trust)
            for name in ["n1", "n2", "n3"] {
                let result = ikFailure {
                    try HeldFolderFiles.createExclusive(named: name, in: held, contents: Data("new".utf8))
                }
                #expect(result == .exists, "\(name)")
            }
            #expect(ikKind(agent + "/n1") == S_IFLNK, "the planted link was replaced")
            #expect(ikKind(outside + "/n1-target") == nil, "written through the link")
            #expect(ikKind(agent + "/n2") == S_IFIFO, "the FIFO was replaced")
            #expect(try Data(contentsOf: URL(fileURLWithPath: agent + "/n3")) == Data("keep".utf8))
            #expect(ikTemporaries(agent).isEmpty, "\(ikTemporaries(agent))")

            #expect(ikFailure {
                try HeldFolderFiles.createExclusive(named: "a/b", in: held, contents: Data("new".utf8))
            } == .notPlain)
            try HeldFolderFiles.createExclusive(named: "fresh", in: held, contents: Data("new".utf8), mode: 0o640)
            #expect(try Data(contentsOf: URL(fileURLWithPath: agent + "/fresh")) == Data("new".utf8))
            #expect(ikKind(agent + "/fresh") == S_IFREG)
            #expect(ikPermissions(agent + "/fresh") == 0o640)
            #expect(ikTemporaries(agent).isEmpty, "\(ikTemporaries(agent))")
        }
    }

    /// A write that fails (ENOSPC injected) throws `.failed(ENOSPC)` and leaves neither the name nor a temporary entry,
    /// for both forms of the create.
    /// Revert (k-temp): HostWriteSafety.swift `HeldFolderFiles.create`, step 6's line
    /// `if !installed { _ = unlinkat(folder.descriptor, temporary, 0) }` removed: a `.nucleic-new-…` entry is left.
    @Test func aFailedWriteLeavesNothing() throws {
        let scratch = try IKScratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let sourcePath = scratch.path("source.txt")
        try Data("source".utf8).write(to: URL(fileURLWithPath: sourcePath))
        let trust = ikTrust([agent])
        try HostGitTrust.$override.withValue(trust) {
            let held = try HeldFolders.open(agent, trust: trust)
            let source = try OpenedSourceFile.open(sourcePath)
            let fromContents = HeldFolderFiles.$testWriteFailure.withValue(ENOSPC) {
                ikFailure { try HeldFolderFiles.createExclusive(named: "f", in: held, contents: Data("x".utf8)) }
            }
            #expect(fromContents == .failed(ENOSPC))
            let fromSource = HeldFolderFiles.$testWriteFailure.withValue(ENOSPC) {
                ikFailure { try HeldFolderFiles.createExclusive(named: "g", in: held, copyingFrom: source, mode: 0o600) }
            }
            #expect(fromSource == .failed(ENOSPC))
            #expect(ikKind(agent + "/f") == nil)
            #expect(ikKind(agent + "/g") == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: agent).isEmpty)
        }
    }

    // MARK: (c) and (d): FIFOs

    /// A FIFO as the source of a copy, and a FIFO read by `SmallFileReads` with a final link allowed, are refused
    /// (`.notRegular`) without waiting for a writer: part K's FIFO watchdog (section 5) finds no reader left 5 s later.
    /// Revert (k-nonblock): HostWriteSafety.swift `SmallFileReads.readRegularFile(named:in:limit:finalLinkAllowed:)`,
    /// `O_NONBLOCK` dropped from the follow-mode `openat(folder.descriptor, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC |
    /// O_NOCTTY)`: the reader blocks until the watchdog opens the writer end (the test still ends), and `firedRead` is
    /// true. (The same edit in `HostWriteCalls.openFollowingNonBlocking` makes `firedOpen` true.)
    @Test(.timeLimit(.minutes(2))) func aFifoIsRefusedWithoutBlocking() throws {
        let scratch = try IKScratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let trust = ikTrust([agent])
        try HostGitTrust.$override.withValue(trust) {
            let sourceFifo = scratch.path("pipe")
            #expect(mkfifo(sourceFifo, 0o600) == 0)
            var openResult: HostFileFailure?
            let firedOpen = ikFifoWatchdogFired(sourceFifo) {
                openResult = ikFailure { try OpenedSourceFile.open(sourceFifo) }
            }
            #expect(openResult == .notRegular)
            #expect(!firedOpen, "the source open waited for a writer")

            let held = try HeldFolders.open(agent, trust: trust)
            #expect(mkfifo(agent + "/pipe2", 0o600) == 0)
            var readResult: HostFileFailure?
            let firedRead = ikFifoWatchdogFired(agent + "/pipe2") {
                readResult = ikFailure {
                    try SmallFileReads.readRegularFile(named: "pipe2", in: held, limit: 1024, finalLinkAllowed: true)
                }
            }
            #expect(readResult == .notRegular)
            #expect(!firedRead, "the follow-mode read waited for a writer")
            #expect(!SmallFileReads.regularFileExists(named: "pipe2", in: held, finalLinkAllowed: true))
        }
    }

    // MARK: (d) SmallFileReads

    // MARK: (e) The decisions

    // MARK: Texts

}

// MARK: - Helpers

/// Eight lower-case hex digits for a scratch name.
private func ikHex() -> String {
    String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
}

/// A trust snapshot whose only agent-writable roots are `roots`.
private func ikTrust(_ roots: [String]) -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: roots, exemptCommonDirectories: [])
}

/// The HostFileFailure `body` threw; nil when it returned; `.failed(Int32.min)` for any other error.
private func ikFailure<T>(_ body: () throws -> T) -> HostFileFailure? {
    do {
        _ = try body()
        return nil
    } catch let failure as HostFileFailure {
        return failure
    } catch {
        return .failed(Int32.min)
    }
}

/// The kind of the entry at `path` (`lstat`: a link is a link), or nil when there is none.
private func ikKind(_ path: String) -> mode_t? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    return info.st_mode & S_IFMT
}

/// The permission bits of the entry at `path` (`lstat`), or nil.
private func ikPermissions(_ path: String) -> mode_t? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    return info.st_mode & 0o777
}

/// Device and inode of `path` (`stat`, links followed), or nil.
private func ikIdentity(_ path: String) -> SessionFileOpen.Identity? {
    var info = stat()
    guard stat(path, &info) == 0 else { return nil }
    return SessionFileOpen.Identity(info)
}

/// The temporary entries a create leaves behind in `folder`.
private func ikTemporaries(_ folder: String) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasPrefix(".nucleic-new-") }
}

/// Part K's FIFO watchdog (section 5): 5 s after the start, `open(fifo, O_WRONLY | O_NONBLOCK)`; it succeeds only while a
/// reader holds the FIFO open (or waits in its `open`), and then sets the flag and closes. `body` runs meanwhile; the
/// function then waits (bounded, 60 s) for the watchdog to have run and answers the flag.
private func ikFifoWatchdogFired(_ fifo: String, during body: () -> Void) -> Bool {
    let flag = IKWatchdogFlag()
    let ran = DispatchSemaphore(value: 0)
    DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
        let descriptor = open(fifo, O_WRONLY | O_NONBLOCK)
        if descriptor >= 0 {
            flag.fire()
            _ = close(descriptor)
        }
        ran.signal()
    }
    body()
    _ = ran.wait(timeout: .now() + 60)
    return flag.value
}

/// The watchdog's flag.
private final class IKWatchdogFlag: Sendable {
    private let fired = Mutex<Bool>(false)
    func fire() { fired.withLock { $0 = true } }
    var value: Bool { fired.withLock { $0 } }
}

private struct IKSetupFailure: Error {}

/// A scratch folder `nucleic-tests-6ik0-<8 hex>` under `NSTemporaryDirectory()`: `given` as made (on macOS the `/var/…`
/// spelling), `root` its `realpath` (on macOS `/private/var/…`). Removed by `cleanup`, only when its name is ours.
private struct IKScratch {
    let given: String
    let root: String

    init() throws {
        let made = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6ik0-" + ikHex())
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        guard let resolved = realpath(made, nil) else { throw IKSetupFailure() }
        defer { free(resolved) }
        given = made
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
        guard HostPathBytes.lastComponent(root).hasPrefix("nucleic-tests-6ik0-") else { return }
        try? FileManager.default.removeItem(atPath: root)
    }
}
#endif
