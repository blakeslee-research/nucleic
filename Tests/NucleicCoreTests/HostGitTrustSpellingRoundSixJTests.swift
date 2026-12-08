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

// Round 6j, writer 6j-W0 (plan `h3-6j-plan.md`, section 6 "6j-W0" (g); reviews S6i-2, S6i-3, S6i-6, S6i-7; decisions H3-D208,
// H3-D209; the supervisor's addendum P3 (host-run wins in `make` and in `merging` alike)):
// - H3-D209: the case-fold-only scalars (final sigma and its eight companions) are one key with their folds.
// - H3-D208: a root above the firmlink point (`/System/Volumes/Data`, `/System`, ...) also holds the short names.
// - S6i-6: a real, existing nested project under the other name of its folder reaches the exempt filter and is not exempt.
// - S6i-7: "outermost" compares the folded key's length.
// - P3: the host-run hashes follow the project ids that hold them (`HostGitTrustSnapshot.hostRunHolders`).
// Scratch folders are `nucleic-tests-6j0-<8 hex>` under the system temporary folder, removed in `defer`; nothing touches the
// real home, data root or control base (the snapshots are built by value from scratch paths).

#if DEBUG && !os(Windows)
@Suite("Host git trust spelling, round 6j", .hostGitTestTrust)
struct HostGitTrustSpellingRoundSixJTests {
    // MARK: H3-D209, case folding

    /// Final sigma and sigma are one key (a case-insensitive APFS treats them as one name), as are the other symbol forms
    /// whose case fold differs from their lower-case mapping. Round 6k (H3-D214): the micro sign and U+1C80 too. Round 6l
    /// (RK1-1): the dotless i is NOT merged with i (APFS keeps two entries), as in round 6j.
    /// Revert that fails it (row j-fold-sigma): HostPathBytes.swift, `apfsFoldKey`: the `else if let folded =
    /// caseFoldOnly(scalar) { … }` branch removed.
    @Test func finalSigmaAndSigmaAreOneKey() {
        #expect(HostPathBytes.apfsFoldKey("a\u{3C2}") == HostPathBytes.apfsFoldKey("a\u{3C3}"))
        #expect(HostPathBytes.apfsFoldKey("\u{39B}\u{3CC}\u{3B3}\u{3BF}\u{3C2}") == HostPathBytes.apfsFoldKey("\u{39B}\u{3CC}\u{3B3}\u{3BF}\u{3C3}"))
        // Each of the nine: the scalar and its fold.
        for (scalar, folded) in [
            (0x3C2, 0x3C3), (0x3D0, 0x3B2), (0x3D1, 0x3B8), (0x3D5, 0x3C6), (0x3D6, 0x3C0), (0x3F0, 0x3BA),
            (0x3F1, 0x3C1), (0x3F5, 0x3B5), (0x345, 0x3B9),
            // Round 6k (class T, H3-D214; RJ5-5): the micro sign and the first Cyrillic form of U+1C80-U+1C88.
            (0xB5, 0x3BC), (0x1C80, 0x432),
        ] as [(UInt32, UInt32)] {
            let left = String(Character(Unicode.Scalar(scalar)!))
            let right = String(Character(Unicode.Scalar(folded)!))
            #expect(HostPathBytes.apfsFoldKey("n" + left) == HostPathBytes.apfsFoldKey("n" + right), "U+\(String(scalar, radix: 16))")
            #expect(HostPathBytes.caseFoldOnly(Unicode.Scalar(scalar)!) == Unicode.Scalar(folded)!)
        }
        #expect(HostPathBytes.caseFoldOnly("a") == nil && HostPathBytes.caseFoldOnly("\u{3C3}") == nil)
        // The dotless i is not merged with i: APFS keeps two entries (measured). Round 6k turned this line to `==` (the full
        // fold reached it); round 6l (RK1-1) turned it back, with its own arm in `apfsFoldKey`.
        #expect(HostPathBytes.apfsFoldKey("\u{131}") != HostPathBytes.apfsFoldKey("i"))
        // Not merged: ordinary different letters.
        #expect(HostPathBytes.apfsFoldKey("\u{3C3}") != HostPathBytes.apfsFoldKey("\u{3C4}"))
        // The old keys are unchanged: ASCII, `ſ`, canonical equivalence.
        #expect(HostPathBytes.apfsFoldKey("Projects") == HostPathBytes.apfsFoldKey("project\u{17F}"))
        #expect(HostPathBytes.apfsFoldKey("\u{E9}") == HostPathBytes.apfsFoldKey("E\u{301}"))
        // Through a containment question: a root spelled with the final sigma holds the name spelled with the sigma.
        let roots = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: ["/Users/u-6j0/\u{39B}\u{3CC}\u{3B3}\u{3BF}\u{3C2}"],
            exemptCommonDirectories: [])
        #expect(roots.isInsideAgentWritableRoot("/Users/u-6j0/\u{39B}\u{3CC}\u{3B3}\u{3BF}\u{3C3}/B"))
    }

    // MARK: H3-D208, a root above the firmlink point

    // MARK: S6i-6, real folders through the exempt filter

    /// A non-sandboxed project that EXISTS, nested in a sandboxed one under the other name of its folder, is recorded and
    /// then filtered out of the exempt set (its git runs hardened), in both namings. macOS only: `/System/Volumes/Data` is
    /// the firmlink of the boot volume. Unlike round 6i's string-only test, B exists, so it reaches the exempt filter
    /// (an absent B was dropped as "missing below a root" before it).
    /// Revert that fails it (row j-fold-exempt, the same edit as i-fold): HostPathBytes.swift, `containmentKey`: `return
    /// PathKey(bytes: Array(rest))` → `return PathKey(bytes: folded)` (B is then outside every root and exempt).
    @Test func anExistingNestedProjectUnderTheDataNameIsNotExempt() throws {
        #if os(macOS)
        let scratch = try Scratch6j0()
        defer { scratch.remove() }
        let control = try scratch.directory("control")
        let sessions = try scratch.directory("sessions")
        let a = try scratch.directory("A")
        let b = try scratch.directory("A/B")
        let long = "/System/Volumes/Data"
        try #require(FileManager.default.fileExists(atPath: long + a), "the firmlink name of the scratch folder does not exist")
        for (sandboxedRoot, nestedRoot) in [(a, long + b), (long + a, b)] {
            let boxed = Project(
                name: "A", rootPath: sandboxedRoot, defaultBranch: "main", sandbox: ProjectSandbox(enabled: true))
            let nested = Project(name: "B", rootPath: nestedRoot, defaultBranch: "main", sandbox: nil)
            let snapshot = HostGitTrustSnapshot.make(projects: [boxed, nested], controlBase: control, sessionsRoot: sessions)
            // B was recorded (it reached the filter) ...
            #expect(snapshot.recordedCommonDirectories.contains { $0.hasSuffix("/B/.git") }, "\(snapshot.recordedCommonDirectories)")
            // ... and is not exempt, in either spelling of its common directory.
            #expect(snapshot.exemptCommonDirectories.isEmpty, "\(sandboxedRoot) / \(nestedRoot): \(snapshot.exemptCommonDirectories)")
            #expect(!snapshot.keepsRepositoryPrograms(commonDirectory: nestedRoot + "/.git"))
            #expect(snapshot.isInsideAgentWritableRoot(nestedRoot))
        }
        #endif
    }

    // MARK: S6i-7, the outermost root

    // MARK: P3, host-run wins; hashes leave with the project that held them

    /// The host-run project of the two turns its sandbox on (the same `Project` value, as the app keeps a project's id):
    /// the hash leaves, because nobody runs that repository on the Mac any more. With a second host-run project on the
    /// repository that was not given to the merge, it stays.
    /// Revert that fails it (row j-hostrun-leave): HostGitTypes.swift, `build`: `let remaining = ids.subtracting(given)` →
    /// `let remaining = ids` (a hash never leaves in a merge).
    @Test func aHashLeavesWhenTheProjectThatHeldItTurnsItsSandboxOn() throws {
        let scratch = try Scratch6j0()
        defer { scratch.remove() }
        let fixture = try Fixture(scratch)
        let plain = fixture.project("plain")
        let boxed = fixture.project("boxed", sandboxed: true)
        var turnedOn = plain
        turnedOn.sandbox = ProjectSandbox(enabled: true)

        let before = fixture.make([plain, boxed])
        #expect(before.hostRunRepositoryHashes.contains(fixture.hash))
        let after = before.merging(projects: [turnedOn])
        #expect(!after.hostRunRepositoryHashes.contains(fixture.hash))
        #expect(after.hostRunHolders[fixture.hash] == nil)
        // The same through the app's real path: base roots added first, then the merge.
        let viaFixedRoots = before.addingFixedRoots(["/nucleic-tests-6j0-fixed-\(scratch.hex)"]).merging(projects: [turnedOn])
        #expect(!viaFixedRoots.hostRunRepositoryHashes.contains(fixture.hash))

        // A second host-run project on the repository, not given to the merge, keeps the hash.
        let second = fixture.project("second")
        let two = fixture.make([plain, second])
        #expect(two.hostRunHolders[fixture.hash] == [plain.id, second.id])
        let one = two.merging(projects: [turnedOn])
        #expect(one.hostRunRepositoryHashes.contains(fixture.hash))
        #expect(one.hostRunHolders[fixture.hash] == [second.id])
        // And it leaves when the second one turns its sandbox on as well.
        var secondOn = second
        secondOn.sandbox = ProjectSandbox(enabled: true)
        #expect(!one.merging(projects: [secondOn]).hostRunRepositoryHashes.contains(fixture.hash))
    }

    // MARK: H3-D188, the route key

    /// A refusal that carries no repository carries `routeKey(forWorkTree:)`; a work tree outside every agent-writable
    /// folder is in no sandbox's mounts, so its text names no command, while one inside keeps the agent route.
    /// Round 6k (class T, inverted by H3-D216; RJ5-1): the withheld form shows the route key's own text M96

    // MARK: Helpers

    /// Two projects' worth of folders under one scratch root, the control base and the sessions root, and the hash the
    /// texts ask with for a project at `repo`.
    private struct Fixture {
        let scratch: Scratch6j0
        let control: String
        let sessions: String

        init(_ scratch: Scratch6j0) throws {
            self.scratch = scratch
            control = try scratch.directory("control")
            sessions = try scratch.directory("sessions")
            try scratch.directory("repo")
            try scratch.directory("other")
        }

        var hash: String { hash(of: "repo") }

        func hash(of name: String) -> String {
            HostGitNotices.repositoryHash(commonDirectory: scratch.base + "/" + name + "/.git")
        }

        /// A project at `repo` (or at `at`), sandboxed or not; every call makes a new project id.
        func project(_ name: String, at folder: String = "repo", sandboxed: Bool = false) -> Project {
            Project(
                name: name, rootPath: scratch.base + "/" + folder, defaultBranch: "main",
                sandbox: sandboxed ? ProjectSandbox(enabled: true) : nil)
        }

        func make(_ projects: [Project]) -> HostGitTrustSnapshot {
            HostGitTrustSnapshot.make(projects: projects, controlBase: control, sessionsRoot: sessions)
        }
    }
}

/// A fresh folder `nucleic-tests-6j0-<8 hex>` under the system temporary directory, by its real path.
private struct Scratch6j0 {
    let base: String
    let hex: String

    init() throws {
        hex = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let raw = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6j0-\(hex)")
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        guard let resolved = realpath(raw, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(resolved) }
        base = String(cString: resolved)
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
