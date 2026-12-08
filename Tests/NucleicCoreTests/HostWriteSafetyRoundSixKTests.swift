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
