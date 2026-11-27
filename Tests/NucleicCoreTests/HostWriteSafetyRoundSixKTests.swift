// Round 6k, writer 6k-W2 (`h3-6k-plan.md` section 4 "6k-W2", finding RJ4-1, decision H3-D218; report
// `.orchestra-notes/h3-6k-w2.md`): the clone-based copy and a source that carries a file lock. Every test works in a
// throwaway scratch folder named `nucleic-tests-6k2-<8 hex>` under `NSTemporaryDirectory()` (resolved with `realpath`),
// with an injected trust snapshot; never the real home, the real data root or the real control base, and nothing is
// written outside the scratch folder, also not under a revert. A test that locks a file (`chflags`) clears every flag in
// the scratch folder in a `defer` that runs on every path BEFORE the folder is removed (that `defer` is declared after the
// clean-up one, so it runs first), and none needs elevated rights. The proof of each test is a value (an error, the
// entries of a folder, a counter), never a time. Each test names the one edit that makes it fail, or says "Pin".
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

@Suite("Round 6k (6k-W2): the copy of a locked source", .serialized, .hostGitTestTrust)
struct HostWriteSafetyRoundSixKTests {
    /// macOS: a source that carries `UF_IMMUTABLE` (Finder's "Locked") is copied by the LOOP, not cloned: the copy lands
    /// with the source's bytes and no lock flag of its own, no clone was made, and no `.nucleic-new-*` entry is left.
    /// Round 6l (RK3-1): the copy runs with the clone call answering `EIO` (`testCloneFailure`), so REACHING the clone at
    /// all is the failure: with the guard the clone is never tried and the loop copies; without it the injected `EIO`
    /// ends the copy. (In 6k the backstop caught the locked clone the guard would have avoided, and the test passed
    /// either way.)
    /// Revert (row k-lock-noclone, restated): HostWriteSafety.swift `cloneTemporary`: the source-flags check (the
    /// `if cloneChecks { … }` block after the cancellation check) removed: the clone loop is entered, the injected `EIO`
    /// is thrown as `.failed(EIO)`, and the first expectation fails.
    @Test func aLockedSourceIsCopiedAndLeavesNothing() throws {
        #if os(macOS)
        let scratch = try K2Scratch()
        defer { scratch.cleanup() }
        defer { k2ClearEveryFlag(scratch.root) }
        let agent = try scratch.folder("agent")
        let sourcePath = scratch.path("locked.bin")
        let bytes = Data("bytes of a locked source".utf8)
        try bytes.write(to: URL(fileURLWithPath: sourcePath))
        try #require(chflags(sourcePath, 0x0000_0002) == 0, "the fixture could not lock its file")
        let trust = k2Trust([agent])
        let clones = HostGitHeldPeak()
        let failure = HostGitTrust.$override.withValue(trust) {
            k2Failure {
                let held = try HeldFolders.open(agent, trust: trust)
                let source = try OpenedSourceFile.open(sourcePath)
                _ = try HeldFolderFiles.$testCloneFailure.withValue(EIO) {
                    try HeldFolderFiles.$testClones.withValue(clones) {
                        try HeldFolderFiles.createExclusive(
                            named: "copy", in: held, copyingFrom: source, mode: source.mode)
                    }
                }
            }
        }
        #expect(failure == nil, "\(String(describing: failure))")
        #expect(clones.peak == 0, "a locked source was cloned")
        #expect(FileManager.default.contents(atPath: agent + "/copy") == bytes)
        #expect((k2Flags(agent + "/copy") ?? 0xFFFF_FFFF) & 0x0000_0002 == 0, "the copy is locked")
        #expect(k2Temporaries(agent).isEmpty, "\(k2Temporaries(agent))")
        #endif
    }

    /// macOS (round 6l, RK3-1): the BACKSTOP alone. With only the check before the clone off
    /// (`testCloneSkipsSourceCheck`), a locked source IS cloned and the clone carries the lock (measured, facts3 B1); the
    /// clone's own check finds it, clears the lock bits by descriptor, unlinks it before it is counted, and the loop
    /// copies: the copy lands with the source's bytes and no lock, no clone was counted, no `.nucleic-new-*` is left.
    /// Revert (row l-lock-backstop): HostWriteSafety.swift `cloneTemporary`: the backstop (the `if lockedClone { … }`
    /// block) removed: the locked clone is counted and kept as the temporary, `fchmod` answers `EPERM`, the copy fails
    /// with `.failed(EPERM)` (`create`'s clean-up then removes the temporary): the first two expectations fail.
    @Test func aLockedCloneFoundAfterTheCheckIsDiscarded() throws {
        #if os(macOS)
        let scratch = try K2Scratch()
        defer { scratch.cleanup() }
        defer { k2ClearEveryFlag(scratch.root) }
        let agent = try scratch.folder("agent")
        let sourcePath = scratch.path("locked.bin")
        let bytes = Data("bytes of a source locked after the check".utf8)
        try bytes.write(to: URL(fileURLWithPath: sourcePath))
        try #require(chflags(sourcePath, 0x0000_0002) == 0, "the fixture could not lock its file")
        let trust = k2Trust([agent])
        let clones = HostGitHeldPeak()
        let failure = HostGitTrust.$override.withValue(trust) {
            k2Failure {
                let held = try HeldFolders.open(agent, trust: trust)
                let source = try OpenedSourceFile.open(sourcePath)
                _ = try HeldFolderFiles.$testCloneSkipsSourceCheck.withValue(true) {
                    try HeldFolderFiles.$testClones.withValue(clones) {
                        try HeldFolderFiles.createExclusive(
                            named: "copy", in: held, copyingFrom: source, mode: source.mode)
                    }
                }
            }
        }
        #expect(failure == nil, "\(String(describing: failure))")
        #expect(clones.peak == 0, "the locked clone was kept and counted")
        #expect(FileManager.default.contents(atPath: agent + "/copy") == bytes)
        #expect((k2Flags(agent + "/copy") ?? 0xFFFF_FFFF) & 0x0000_0002 == 0, "the copy is locked")
        #expect(k2Temporaries(agent).isEmpty, "\(k2Temporaries(agent))")
        #endif
    }

    /// macOS: with BOTH flag checks off (`testCloneIgnoresSourceFlags`), a locked source IS cloned, the clone carries the
    /// lock, `fchmod` answers `EPERM` and the copy fails with `.failed(EPERM)`: and the locked temporary entry is gone, no
    /// `.nucleic-new-*` is left in the folder.
    /// Revert (row k-lock-cleanup): HostWriteSafety.swift `create`'s `defer`: the `fchflags(descriptor, ...)` line of the
    /// Darwin block removed: `unlinkat` answers `EPERM` for the locked temporary, which stays: the last expectation
    /// fails (the failure value itself is `EPERM` either way).
    @Test func aLockedCloneIsRemovedWhenTheCopyFails() throws {
        #if os(macOS)
        let scratch = try K2Scratch()
        defer { scratch.cleanup() }
        defer { k2ClearEveryFlag(scratch.root) }
        let agent = try scratch.folder("agent")
        let sourcePath = scratch.path("locked.bin")
        try Data("bytes of a locked source".utf8).write(to: URL(fileURLWithPath: sourcePath))
        try #require(chflags(sourcePath, 0x0000_0002) == 0, "the fixture could not lock its file")
        let trust = k2Trust([agent])
        let clones = HostGitHeldPeak()
        let failure = HostGitTrust.$override.withValue(trust) {
            k2Failure {
                let held = try HeldFolders.open(agent, trust: trust)
                let source = try OpenedSourceFile.open(sourcePath)
                _ = try HeldFolderFiles.$testCloneIgnoresSourceFlags.withValue(true) {
                    try HeldFolderFiles.$testClones.withValue(clones) {
                        try HeldFolderFiles.createExclusive(
                            named: "copy", in: held, copyingFrom: source, mode: source.mode)
                    }
                }
            }
        }
        #expect(failure == .failed(EPERM), "\(String(describing: failure))")
        #expect(clones.peak == 1, "the clone of the locked source was not made: the seam did not open")
        #expect(!FileManager.default.fileExists(atPath: agent + "/copy"))
        #expect(k2Temporaries(agent).isEmpty, "\(k2Temporaries(agent))")
        #endif
    }

    /// macOS, pin: a source that carries only `UF_HIDDEN` (not a lock) is still CLONED: the guard names the six lock bits
    /// and is not "any flag". The copy lands, one clone was made, nothing is left.
    @Test func aHiddenSourceIsStillCloned() throws {
        #if os(macOS)
        let scratch = try K2Scratch()
        defer { scratch.cleanup() }
        defer { k2ClearEveryFlag(scratch.root) }
        let agent = try scratch.folder("agent")
        let sourcePath = scratch.path("hidden.bin")
        let bytes = Data("bytes of a hidden source".utf8)
        try bytes.write(to: URL(fileURLWithPath: sourcePath))
        try #require(chflags(sourcePath, 0x0000_8000) == 0, "the fixture could not hide its file")
        let trust = k2Trust([agent])
        let clones = HostGitHeldPeak()
        let failure = HostGitTrust.$override.withValue(trust) {
            k2Failure {
                let held = try HeldFolders.open(agent, trust: trust)
                let source = try OpenedSourceFile.open(sourcePath)
                _ = try HeldFolderFiles.$testClones.withValue(clones) {
                    try HeldFolderFiles.createExclusive(named: "copy", in: held, copyingFrom: source, mode: source.mode)
                }
            }
        }
        #expect(failure == nil, "\(String(describing: failure))")
        #expect(clones.peak == 1, "a source that is only hidden was not cloned")
        #expect(FileManager.default.contents(atPath: agent + "/copy") == bytes)
        #expect(k2Temporaries(agent).isEmpty, "\(k2Temporaries(agent))")
        #endif
    }

    /// macOS, pin: the mask names exactly `UF_IMMUTABLE`, `UF_APPEND`, `UF_NOUNLINK`, `SF_IMMUTABLE`, `SF_APPEND` and
    /// `SF_NOUNLINK`, and none of `UF_NODUMP` (0x1), `UF_OPAQUE` (0x8), `UF_HIDDEN` (0x8000).
    @Test func theLockMaskNamesTheSixLockBits() {
        #if os(macOS)
        let mask = HeldFolderFiles.cloneRefusingFlags
        #expect(mask == 0x0000_0002 | 0x0000_0004 | 0x0000_0010 | 0x0002_0000 | 0x0004_0000 | 0x0010_0000)
        #expect(mask & (0x0000_0001 | 0x0000_0008 | 0x0000_8000) == 0)
        #endif
    }
}

#if os(macOS)
/// The `HostFileFailure` the call threw; nil when it returned; `.failed(Int32.min)` for any other error.
private func k2Failure(_ body: () throws -> Void) -> HostFileFailure? {
    do {
        try body()
        return nil
    } catch let failure as HostFileFailure {
        return failure
    } catch {
        return .failed(Int32.min)
    }
}

private func k2Trust(_ roots: [String]) -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: roots, exemptCommonDirectories: [])
}

/// `st_flags` of `path` (`lstat`); nil when it does not exist.
private func k2Flags(_ path: String) -> UInt32? {
    var info = stat()
    return lstat(path, &info) == 0 ? info.st_flags : nil
}

/// The temporary entries a create leaves behind in `folder`.
private func k2Temporaries(_ folder: String) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasPrefix(".nucleic-new-") }.sorted()
}

/// Clears the file flags of `root` and of everything below it (so the scratch folder can be removed under any revert).
private func k2ClearEveryFlag(_ root: String) {
    guard (root as NSString).lastPathComponent.hasPrefix("nucleic-tests-6k2-") else { return }
    _ = chflags(root, 0)
    guard let walk = FileManager.default.enumerator(atPath: root) else { return }
    for case let relative as String in walk { _ = chflags(root + "/" + relative, 0) }
}

private struct K2SetupFailure: Error {}

private struct K2Scratch {
    let root: String

    init() throws {
        let made = (NSTemporaryDirectory() as NSString).appendingPathComponent(
            "nucleic-tests-6k2-" + String(UUID().uuidString.prefix(8)).lowercased())
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        guard let resolved = realpath(made, nil) else { throw K2SetupFailure() }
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
        guard (root as NSString).lastPathComponent.hasPrefix("nucleic-tests-6k2-") else { return }
        try? FileManager.default.removeItem(atPath: root)
    }
}
#endif
#endif
