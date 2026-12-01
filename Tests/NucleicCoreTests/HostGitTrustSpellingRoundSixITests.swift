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

    /// The owners' union folds both names too: a directory one snapshot exempts is not exempt when another snapshot holds
    /// a root around it under the other name. Pin (the union's filter asks the root index, whose fold is the walk's).
    @Test func theUnionFoldsBothNames() {
        let exempting = HostGitTrustSnapshot(
            recordedCommonDirectories: ["/Users/u-6i0/P/.git"], agentWritableRoots: [],
            exemptCommonDirectories: ["/Users/u-6i0/P/.git"])
        let rooted = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: ["/System/Volumes/Data/Users/u-6i0"],
            exemptCommonDirectories: [])
        let union = HostGitTrustOwners.union([exempting, rooted])
        #expect(union.exemptCommonDirectories.isEmpty)
        #expect(union.recordedCommonDirectories == ["/Users/u-6i0/P/.git"])
    }

    // MARK: SP-R1, the base roots

    /// A control base missing at the first merge is held in its real spelling at once (the walk follows `/var` to
    /// `/private/var`, where the lexical fallback kept `/var`), and still after it is made and merged again.
    /// macOS only: `NSTemporaryDirectory()` is `/var/folders/…`, a link to `/private/var/folders/…`.
    /// Revert that fails it (row i-base): HostGitTypes.swift, `baseRoots`: `HostGitTrustWalk.fullyResolved(…)` →
    /// `HostGitTrustWalk.realPath(…)` for both (the first expectation block fails: only `/var/…/cb` is held).
    @Test func aBaseRootMadeLaterGetsItsRealSpelling() throws {
        #if os(macOS)
        let hex = Scratch.newHex()
        let parent = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6i0-\(hex)")
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: parent) }
        let base = parent + "/cb"
        let realParent = try #require(Scratch.realPath(parent))
        let expected = realParent + "/cb"
        #expect(!HostPathBytes.same(base, expected), "NSTemporaryDirectory is not in its /var spelling here")
        #expect(!FileManager.default.fileExists(atPath: base))
        let owner = Owner()
        try ProjectCloner.ControlBaseCache.$testControlBase.withValue(base) {
            HostGitTrust.merge(projects: [], by: owner)
            let first = try #require(Self.snapshot(holding: hex))
            #expect(first.agentWritableRoots.contains { HostPathBytes.same($0, expected) }, "\(first.agentWritableRoots)")
            #expect(first.isInsideAgentWritableRoot(expected + "/x"))

            try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: false)
            #expect(Scratch.realPath(base) == expected)
            HostGitTrust.merge(projects: [], by: owner)
            let second = try #require(Self.snapshot(holding: hex))
            #expect(second.agentWritableRoots.contains { HostPathBytes.same($0, expected) })
            #expect(second.isInsideAgentWritableRoot(expected + "/x"))
        }
        withExtendedLifetime(owner) {}
        #endif
    }

    /// A base root whose real folder appears between two merges (here: the control base is reached through a link made
    /// after the first merge) is added by the second merge, through both merges of `HostGitTrust`.
    /// Reverts that fail it (rows i-rederive-a and i-rederive-b, run apart): HostGitTrust.swift,
    /// (a) `merge(projects:by:)`: `prior.addingFixedRoots(currentBaseRoots()).merging(projects: projects)` →
    ///     `prior.merging(projects: projects)`;
    /// (b) `merge(projects:fixedRoots:by:)`: `prior?.addingFixedRoots(currentBaseRoots())` → `prior`.
    @Test func aBaseRootIsReDerivedOnEveryMerge() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        for (index, mergeWithFixedRoots) in [false, true].enumerated() {
            let base = scratch.base + "/via-\(index)/cb"           // `via-<n>` does not exist yet
            let real = try scratch.directory("real-\(index)")
            let owner = Owner()
            try ProjectCloner.ControlBaseCache.$testControlBase.withValue(base) {
                func merge() {
                    if mergeWithFixedRoots {
                        HostGitTrust.merge(projects: [], fixedRoots: [], by: owner)
                    } else {
                        HostGitTrust.merge(projects: [], by: owner)
                    }
                }
                merge()
                let before = try #require(Self.snapshot(holding: scratch.hex + "/via-\(index)"))
                #expect(!before.agentWritableRoots.contains { HostPathBytes.same($0, real + "/cb") })

                // The folder appears, reached through a link: its real spelling is `real-<n>/cb`.
                try FileManager.default.createSymbolicLink(atPath: scratch.base + "/via-\(index)", withDestinationPath: real)
                try FileManager.default.createDirectory(atPath: real + "/cb", withIntermediateDirectories: false)
                #expect(Scratch.realPath(base) == real + "/cb")
                merge()
                let after = try #require(Self.snapshot(holding: scratch.hex + "/via-\(index)"))
                #expect(after.agentWritableRoots.contains { HostPathBytes.same($0, real + "/cb") },
                        "merge \(mergeWithFixedRoots ? "with fixed roots" : "of projects"): \(after.agentWritableRoots)")
                #expect(after.isInsideAgentWritableRoot(real + "/cb/x"))
                // The earlier spelling stays (a merge never removes a root).
                #expect(after.agentWritableRoots.contains { HostPathBytes.same($0, base) })
            }
            withExtendedLifetime(owner) {}
        }
    }

    // MARK: Helpers

    private final class Owner: Sendable {}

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
