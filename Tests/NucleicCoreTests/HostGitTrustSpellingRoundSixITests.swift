import Foundation
import Testing

@testable import NucleicCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// Round 6i, writer 6i-W0 (plan `h3-6i-plan.md`, section 6 "6i-W0" (e); spelling audit SP-F1, SP-R1; H3-D177, H3-D184):
// - SP-F1: `/Users/u/A` and `/System/Volumes/Data/Users/u/A` are one folder through a firmlink (no link: `realpath` keeps
//   whichever name it was given), so the containment fold rewrites a leading `/System/Volumes/Data/<firmlinked entry>`
//   on both sides of every question (`HostPathBytes.containmentKey`). Pure: these tests need no such folder to exist
//   and run on Linux too.
// - SP-R1: the base roots (control base, sessions root) are spelled `fullyResolved` (never the lexical fallback) and
//   re-derived on every merge of `HostGitTrust`, so a base made (or reached through a new link) after the first merge is
//   held in its real spelling.
// Scratch folders are `nucleic-tests-6i0-<8 hex>` under the system temporary folder, removed in `defer`; the control base
// is bound per task (`ProjectCloner.ControlBaseCache.$testControlBase`), never the real one.

#if DEBUG && !os(Windows)
@Suite("Host git trust spelling, round 6i", .hostGitTestTrust)
struct HostGitTrustSpellingRoundSixITests {
    // MARK: SP-F1, the firmlink fold

    /// Both names of a firmlinked folder give one containment key; a name that is not a firmlinked entry, or only starts
    /// like one, keeps its prefix.
    /// Revert that fails it (row i-fold): HostPathBytes.swift, `containmentKey`: `return PathKey(bytes: Array(rest))` →
    /// `return PathKey(bytes: folded)` (the rewrite removed).
    @Test func bothNamesOfAFirmlinkedFolderAreOneKey() {
        func key(_ path: String) -> [UInt8] { HostPathBytes.containmentKey(path).bytes }
        #expect(key("/System/Volumes/Data/Users/u/A/B") == key("/Users/u/A/B"))
        #expect(key("/System/Volumes/Data/Users/u/A/B") == Array("/users/u/a/b".utf8))
        #expect(key("/system/volumes/DATA/users/U/a") == key("/Users/u/A"))
        #expect(key("/Users") == key("/System/Volumes/Data/Users"))
        #expect(key("/System/Volumes/Data/private/var/x") == key("/private/var/x"))
        #expect(key("/System/Volumes/Data/usr/local/bin") == key("/usr/local/bin"))
        #expect(key("/System/Volumes/Data/System/Library/Caches/c") == key("/System/Library/Caches/c"))
        // Not a firmlinked entry, or only its first letters: the prefix stays.
        #expect(key("/System/Volumes/Data/Other/x") == Array("/system/volumes/data/other/x".utf8))
        #expect(key("/System/Volumes/Data/Usersx/a") == Array("/system/volumes/data/usersx/a".utf8))
        #expect(key("/System/Volumes/Data/usr/bin") == Array("/system/volumes/data/usr/bin".utf8))
        #expect(key("/System/Volumes/Data") == Array("/system/volumes/data".utf8))
        #expect(key("/System/Volumes/Data/") == Array("/system/volumes/data/".utf8))
        // The prefix only at the start.
        #expect(key("/x/System/Volumes/Data/Users") == Array("/x/system/volumes/data/users".utf8))
        // Otherwise exactly the APFS fold.
        for path in ["/Users/u/caf\u{E9}", "/r/\u{17F}rc", "relative/Users", "", "/"] {
            #expect(key(path) == HostPathBytes.apfsFoldKey(path).bytes, "\(path)")
        }
        // The list is the measured one, folded (ASCII lower case).
        #expect(HostPathBytes.firmlinkedEntries.count == 19)
        #expect(HostPathBytes.firmlinkedEntries.allSatisfy { $0 == $0.lowercased() && $0.allSatisfy(\.isASCII) })
        // The snapshot's containment answers agree, on both sides.
        let roots = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: ["/System/Volumes/Data/Users/u-6i0/A"],
            exemptCommonDirectories: [])
        #expect(roots.isInsideAgentWritableRoot("/Users/u-6i0/A/B"))
        #expect(roots.isNestedInAnotherRoot("/Users/u-6i0/A/B"))
        #expect(!roots.isNestedInAnotherRoot("/Users/u-6i0/A"))
        #expect(!roots.isInsideAgentWritableRoot("/Users/u-6i0/Ax"))
    }

    /// A non-sandboxed project nested in a sandboxed one under the other name of its folder is not exempt (its git runs
    /// hardened), in both namings. The folders are not created: the walk keeps a missing tail as written.
    /// Revert that fails it (row i-fold): the same edit as above (B is then recorded and exempt).
    @Test func aNestedProjectUnderTheOtherNameIsNotExempt() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let control = try scratch.directory("control")
        let sessions = try scratch.directory("sessions")
        let user = "u-6i0-" + scratch.hex
        for (sandboxedRoot, nestedRoot) in [
            ("/Users/\(user)/A", "/System/Volumes/Data/Users/\(user)/A/B"),
            ("/System/Volumes/Data/Users/\(user)/A", "/Users/\(user)/A/B"),
        ] {
            let a = Project(
                name: "A", rootPath: sandboxedRoot, defaultBranch: "main", sandbox: ProjectSandbox(enabled: true))
            let b = Project(name: "B", rootPath: nestedRoot, defaultBranch: "main", sandbox: nil)
            let snapshot = HostGitTrustSnapshot.make(projects: [a, b], controlBase: control, sessionsRoot: sessions)
            #expect(snapshot.exemptCommonDirectories.isEmpty, "\(sandboxedRoot) / \(nestedRoot)")
            #expect(snapshot.isInsideAgentWritableRoot(nestedRoot), "\(nestedRoot)")
            #expect(!snapshot.keepsRepositoryPrograms(commonDirectory: nestedRoot + "/.git"))
        }
    }

    // MARK: SP-R1, the base roots

    // MARK: Helpers

    /// The live owner's snapshot that holds a root containing `marker` (a unique scratch name), from the process's table.
    private static func snapshot(holding marker: String) -> HostGitTrustSnapshot? {
        HostGitTrustOwners.shared.liveSnapshots().first { snapshot in
            snapshot.agentWritableRoots.contains { $0.contains(marker) }
        }
    }
}

/// A fresh folder `nucleic-tests-6i0-<8 hex>` under the system temporary directory, by its real path.
private struct Scratch {
    let base: String
    let hex: String

    init() throws {
        hex = Self.newHex()
        let raw = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6i0-\(hex)")
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        guard let resolved = Self.realPath(raw) else { throw CocoaError(.fileNoSuchFile) }
        base = resolved
    }

    static func newHex() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: base)
    }

    @discardableResult
    func directory(_ relative: String) throws -> String {
        let path = base + "/" + relative
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }
}
#endif
