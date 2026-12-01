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

// Round 6h, writer W7 (`.orchestra-notes/h3-6h-perf-probe.md`, `.orchestra-notes/h3-6h-w7.md`): the trust snapshot's
// containment checks answer from an index of its folded roots (`HostGitTrustRootIndex`) instead of folding every root on
// every call, and the owners' table no longer throws its cached union away on a write of identical content. A pure
// optimisation: these tests prove the answers are today's (a copy of today's loop is kept below as the reference) and
// count folds and union computations instead of measuring time. Every count is task-local or per table, so tests running
// in parallel never see each other's work.

#if DEBUG && !os(Windows)
@Suite("Host git trust, round 6h: the root index answers as the loop did, at one fold per check")
struct HostGitTrustRoundSixHTests {
    // MARK: Equivalence

    /// The corpus: hand-written edge cases and a generated table (fixed seed), thousands of (root set, path) pairs; on
    /// each, `isInsideAgentWritableRoot`, `isNestedInAnotherRoot`, the resolver's "outermost root" and the index's own
    /// `contains` (what `HostGitTrustWalk.resolve(_:index:)` asks for every prefix it walks, and what
    /// `isInsideAny(_:index:)` returns) give the answer of today's loop.
    /// Revert that fails it: in `HostGitTrustRootIndex.contains(key:strictly:)`, drop `key[end] == HostPathBytes.slash &&`
    /// from the prefix loop's `where` clause, so `/a/bc` reads as inside `/a/b`; or drop the `!(strictly && key ==
    /// [HostPathBytes.slash])` clause, so `/` reads as nested in the root `/`.
    @Test func theIndexAnswersExactlyAsTodaysLoopOnEveryPairOfTheCorpus() {
        var mismatches: [String] = []
        var pairs = 0
        func check(_ roots: [String], _ paths: [String]) {
            let snapshot = HostGitTrustSnapshot(
                recordedCommonDirectories: [], agentWritableRoots: roots, exemptCommonDirectories: [])
            let index = HostGitTrustRootIndex(roots: roots)
            for path in paths {
                pairs += 1
                let inside = TodaysTrustLoop.isInside(path, roots: roots)
                let nested = TodaysTrustLoop.isNested(path, roots: roots)
                let outermost = TodaysTrustLoop.outermost(path, roots: roots)
                let answers = (
                    snapshot.isInsideAgentWritableRoot(path), index.contains(path),
                    snapshot.isNestedInAnotherRoot(path), index.containsStrictly(path),
                    snapshot.outermostAgentWritableRoot(containing: path))
                guard answers.0 == inside, answers.1 == inside, answers.2 == nested, answers.3 == nested,
                      HostPathBytes.same(answers.4, outermost)
                else {
                    if mismatches.count < 20 {
                        mismatches.append("roots=\(roots.map(\.debugDescription)) path=\(path.debugDescription)")
                    }
                    continue
                }
            }
        }

        // Hand-written: each root set against every edge path (and its own roots, and what lies just beside them).
        for roots in Self.edgeRootSets {
            check(roots, Self.edgePaths + roots.flatMap { [$0, $0 + "/x", $0 + "x", $0 + "/", String($0.dropLast())] })
        }
        // Generated, fixed seed: root sets of 0 to 12 roots, many derived from the paths so that hits are frequent.
        var generator = SeededGenerator(seed: 0x6A_7713_2026_1120)
        for _ in 0..<80 {
            let pool = (0..<40).map { _ in Self.randomPath(&generator) }
            let roots = (0..<Int.random(in: 0...12, using: &generator)).map { _ in
                Self.randomRoot(from: pool, &generator)
            }
            let derived = roots.flatMap { root in
                [root, root + "/" + Self.randomComponent(&generator), root + Self.randomComponent(&generator),
                 root.uppercased(), root.decomposedStringWithCanonicalMapping + "/q",
                 root.precomposedStringWithCanonicalMapping]
            }
            check(roots, pool + derived)
        }
        #expect(pairs > 5_000, "the corpus shrank: \(pairs) pairs")
        #expect(mismatches.isEmpty, "the index differs from today's loop: \(mismatches)")
    }

    /// Pins of today's answers that rest on the precondition that `path` is canonical (none of them is changed here; see the
    /// report): a `..` is compared as a name, so `/a/../a/b` is not inside `/a/b` and `/a/b/../c` is; a root with a
    /// trailing `/` holds only itself and what lies below a doubled slash; an empty root holds every absolute path.
    /// Revert that fails it: any index that normalises `..` or trailing slashes before the lookup.
    @Test func todaysAnswersForNonCanonicalInputStayAsTheyWere() {
        func snapshot(_ roots: [String]) -> HostGitTrustSnapshot {
            HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: roots, exemptCommonDirectories: [])
        }
        #expect(!snapshot(["/a/b"]).isInsideAgentWritableRoot("/a/../a/b"))
        #expect(snapshot(["/a/b"]).isInsideAgentWritableRoot("/a/b/../c"))
        #expect(snapshot(["/a/b/"]).isInsideAgentWritableRoot("/a/b/"))
        #expect(!snapshot(["/a/b/"]).isInsideAgentWritableRoot("/a/b/c"))
        #expect(snapshot(["/a/b/"]).isInsideAgentWritableRoot("/a/b//c"))
        #expect(!snapshot(["/a/b/"]).isInsideAgentWritableRoot("/a/b"))
        #expect(snapshot([""]).isInsideAgentWritableRoot("/anything"))
        #expect(snapshot([""]).isInsideAgentWritableRoot(""))
        #expect(!snapshot([""]).isInsideAgentWritableRoot("relative"))
        #expect(snapshot(["/"]).isInsideAgentWritableRoot("/"))
        #expect(!snapshot(["/"]).isNestedInAnotherRoot("/"))
        #expect(snapshot(["/"]).isNestedInAnotherRoot("/a"))
        #expect(!snapshot(["/"]).isInsideAgentWritableRoot(""))
        #expect(!snapshot([]).isInsideAgentWritableRoot("/"))
        // Folded on both sides: the other normal form, the other case, `ſ` and the Kelvin sign are inside; equal in folded
        // bytes is not "another" root.
        #expect(snapshot(["/caf\u{E9}"]).isInsideAgentWritableRoot("/CAFE\u{301}/x"))
        #expect(snapshot(["/\u{17F}rc"]).isInsideAgentWritableRoot("/SRC/x"))
        #expect(snapshot(["/\u{212A}eys"]).isInsideAgentWritableRoot("/keys"))
        #expect(!snapshot(["/caf\u{E9}", "/CAFE\u{301}"]).isNestedInAnotherRoot("/cafe\u{301}"))
        #expect(snapshot(["/a", "/A/b"]).isNestedInAnotherRoot("/a/B"))
        // A byte component, never a cluster: a mark after the slash stays its own component.
        #expect(snapshot(["/r"]).isInsideAgentWritableRoot("/r/\u{301}x"))
        #expect(!snapshot(["/r/x"]).isInsideAgentWritableRoot("/r/x\u{600}/y"))
    }

    // MARK: Counts

    /// One check folds the path once, with 4 roots and with 400 (before: 1 + R folds). The strict check and the outermost
    /// root likewise.
    /// Revert that fails it: restore `isInsideAgentWritableRoot`'s loop, `agentWritableRoots.contains {
    /// HostGitTrustWalk.isInside(key, root: HostGitTrustWalk.folded($0)) }` (401 folds at 400 roots).
    @Test func aContainmentCheckFoldsThePathOnceWhateverTheRootCount() {
        let base = "/nucleic-tests-perf-\(UUID().uuidString)"
        for count in [4, 400] {
            let roots = Self.perfRoots(base: base, count: count)
            let snapshot = HostGitTrustSnapshot(
                recordedCommonDirectories: [], agentWritableRoots: roots, exemptCommonDirectories: [])
            let paths = Self.perfPaths(base: base, count: count)
            #expect(paths.count >= 50)
            for path in paths {
                #expect(Self.folds { _ = snapshot.isInsideAgentWritableRoot(path) } == 1, "\(count) roots: \(path)")
                #expect(Self.folds { _ = snapshot.isNestedInAnotherRoot(path) } == 1, "\(count) roots: \(path)")
                #expect(Self.folds { _ = snapshot.outermostAgentWritableRoot(containing: path) } == 1)
            }
            // Building the index is where the roots are folded: once each, at construction.
            #expect(Self.folds { _ = HostGitTrustRootIndex(roots: roots) } == count)
        }
    }

    /// The PATH filter (`HostGitExecutables.filteredSearchPath`, the probe's hottest caller) over a 20-entry PATH costs at
    /// most 2 folds per entry, at 4 roots and at 400 (before: 2·20·(1 + R), 16,040 at 400 roots).
    /// Revert that fails it: the same as above (the filter asks `isInsideAgentWritableRoot` twice per entry).
    @Test func theSearchPathFilterCostDoesNotGrowWithRoots() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let entries = try (0..<20).map { try scratch.directory(String(format: "bin%02d", $0)) }
        let searchPath = entries.joined(separator: ":")
        let base = "/nucleic-tests-perf-\(UUID().uuidString)"
        var perSize: [Int] = []
        for count in [4, 400] {
            let trust = HostGitTrustSnapshot(
                recordedCommonDirectories: [], agentWritableRoots: Self.perfRoots(base: base, count: count),
                exemptCommonDirectories: [])
            var kept: [String] = []
            let folds = Self.folds { kept = HostGitExecutables.filteredSearchPath(searchPath, trust: trust) }
            #expect(kept == entries)
            #expect(folds <= 2 * entries.count, "\(count) roots: \(folds) folds")
            perSize.append(folds)
        }
        #expect(perSize[0] == perSize[1])
    }

    /// Secondary guard, a ratio and never an absolute time: 2,000 checks against 400 roots take less than 10 times as long
    /// as against 4 (before: about 100 times). Minimum of 5 interleaved rounds, so a loaded machine slows both sides.
    /// Revert that fails it: the same loop restored in `isInsideAgentWritableRoot`.
    /// TIMING RATIO, NOT A GATING PROOF (round 6i, review Y, Y-T2): a loaded Mac can flip a ratio, so the factor is 10 (was
    /// 3) and the integration's proof table leaves this test out; the fold-count tests above
    /// (`aContainmentCheckFoldsThePathOnceWhateverTheRootCount`, `theSearchPathFilterCostDoesNotGrowWithRoots`) are the
    /// proofs. The suite has no tags, so this comment is the marker.
    @Test func checksAgainstFourHundredRootsCostAboutWhatChecksAgainstFourCost() {
        let base = "/nucleic-tests-perf-\(UUID().uuidString)"
        let small = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: Self.perfRoots(base: base, count: 4),
            exemptCommonDirectories: [])
        let large = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: Self.perfRoots(base: base, count: 400),
            exemptCommonDirectories: [])
        let paths = Self.perfPaths(base: base, count: 4)
        func round(_ snapshot: HostGitTrustSnapshot) -> Duration {
            let clock = ContinuousClock()
            var hits = 0
            let elapsed = clock.measure {
                for step in 0..<2_000 where snapshot.isInsideAgentWritableRoot(paths[step % paths.count]) { hits += 1 }
            }
            #expect(hits >= 0)
            return elapsed
        }
        var bestSmall = Duration.seconds(1_000)
        var bestLarge = Duration.seconds(1_000)
        for _ in 0..<5 {
            bestSmall = min(bestSmall, round(small))
            bestLarge = min(bestLarge, round(large))
        }
        #expect(bestLarge < bestSmall * 10, "400 roots: \(bestLarge); 4 roots: \(bestSmall)")
    }

    // MARK: The owners' table

    /// On a table of its own (no other test's owners): reads with nothing changed are served from the cache; a write of the
    /// identical snapshot, or of a re-merge that yields the identical snapshot, keeps it; a write that differs in any byte
    /// (even one `==` takes as equal: the other normal form) is seen by the very next read; a released owner's roots leave.
    /// Revert that fails it: delete `if let live, live.snapshot.hasSameBytes(as: snapshot) { return true }` in
    /// `HostGitTrustOwners.write` (the identical writes then recompute: the count rises). Replacing `hasSameBytes(as:)` by
    /// `==` there fails the normal-form step instead.
    @Test func anIdenticalWriteKeepsTheUnionAndAChangedOneIsSeenAtOnce() throws {
        let table = HostGitTrustOwners()
        let a = Owner()
        let b = Owner()
        let base = "/nucleic-tests-w7-\(UUID().uuidString)"
        table.update(a) { _ in Self.snapshot([base + "/a"]) }
        table.update(b) { _ in Self.snapshot([base + "/b"]) }
        #expect(Self.roots(table).contains(base + "/a") && Self.roots(table).contains(base + "/b"))
        let warm = table.testUnionComputations
        for _ in 0..<50 { _ = table.liveUnion() }
        #expect(table.testUnionComputations == warm)

        // Identical writes: the union stays cached.
        table.update(a) { _ in Self.snapshot([base + "/a"]) }
        table.update(a) { prior in prior ?? Self.snapshot([]) }
        _ = table.liveUnion()
        #expect(table.testUnionComputations == warm)

        // A new root: seen by the next read, with no wait.
        table.update(a) { _ in Self.snapshot([base + "/a", base + "/new"]) }
        #expect(table.liveUnion()?.isInsideAgentWritableRoot(base + "/new/x") == true)
        #expect(table.testUnionComputations == warm + 1)

        // `==` but not the same bytes (precomposed against decomposed): a change, so the union is recomputed and lists
        // the new bytes.
        table.update(a) { _ in Self.snapshot([base + "/caf\u{E9}"]) }
        _ = table.liveUnion()
        let composed = table.testUnionComputations
        #expect(Self.snapshot([base + "/caf\u{E9}"]) == Self.snapshot([base + "/cafe\u{301}"]))
        table.update(a) { _ in Self.snapshot([base + "/cafe\u{301}"]) }
        #expect(Self.roots(table).contains { HostPathBytes.same($0, base + "/cafe\u{301}") })
        #expect(!Self.roots(table).contains { HostPathBytes.same($0, base + "/caf\u{E9}") })
        #expect(table.testUnionComputations > composed)

        // A released owner: its roots leave at the next read.
        do {
            let c = Owner()
            table.update(c) { _ in Self.snapshot([base + "/c"]) }
            withExtendedLifetime(c) { #expect(Self.roots(table).contains(base + "/c")) }
        }
        #expect(!Self.roots(table).contains(base + "/c"))
        #expect(Self.roots(table).contains(base + "/b"))
        withExtendedLifetime((a, b)) {}
    }

    /// The product's path on a table of its own: a project list merged again unchanged (every project-list save does
    /// this) yields a snapshot with the same bytes, and the union stays cached.
    /// Revert that fails it: the same deletion as above.
    @Test func aReMergeOfUnchangedProjectsKeepsTheUnion() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let control = try scratch.directory("control")
        let sessions = try scratch.directory("sessions")
        let code = try scratch.directory("code")
        try scratch.directory("code/.nucleic/worktrees")
        let projects = [Self.project(code, sandboxed: true)]
        let table = HostGitTrustOwners()
        let owner = Owner()
        func merge() {
            table.update(owner) { prior in
                prior?.merging(projects: projects)
                    ?? HostGitTrustSnapshot.make(projects: projects, controlBase: control, sessionsRoot: sessions)
            }
        }
        merge()
        let first = try #require(table.liveUnion())
        let warm = table.testUnionComputations
        merge()
        merge()
        let again = try #require(table.liveUnion())
        #expect(again.hasSameBytes(as: first))
        #expect(table.testUnionComputations == warm)
        #expect(again.isInsideAgentWritableRoot(code + "/x"))
        withExtendedLifetime(owner) {}
    }

    /// The new-chat rule on the process's own table: `SessionController` merges a chat's project and reads `current` on the
    /// next line, with nothing awaited in between (SessionController.swift, before a container turn). The merge's new root
    /// is in that read.
    /// Revert that fails it: in `HostGitTrustOwners.write`, skip the `version` bump for a write that changes content too
    /// (the read then serves the union cached before the merge).
    @Test func aRootMergedForANewChatIsInTheVeryNextRead() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let first = try scratch.directory("first")
        let second = try scratch.directory("second")
        try scratch.directory("first/.nucleic/worktrees")
        try scratch.directory("second/.nucleic/worktrees")
        let owner = Owner()
        HostGitTrust.merge(projects: [Self.project(first, sandboxed: true)], by: owner)
        #expect(HostGitTrust.current.isInsideAgentWritableRoot(first))
        HostGitTrust.merge(projects: [Self.project(second, sandboxed: true)], by: owner)
        #expect(HostGitTrust.current.isInsideAgentWritableRoot(second + "/src"))
        #expect(HostGitTrust.current.isInsideAgentWritableRoot(first))
        withExtendedLifetime(owner) {}
    }

    // MARK: The bounded walk

    /// `rootsFixedPoint` builds its index in every pass from that pass's roots. Here pass 1 follows the link `code/L` (no
    /// root encloses it yet) and adds `code`; pass 2, with `code` a root, finds the link below a root and drops its target;
    /// the list settles without the target, which the fully resolved forms then append LAST. An index kept from pass 1
    /// would follow the link again and settle with the target before `code`.
    /// Revert that fails it: hoist `let index = HostGitTrustRootIndex(roots: current)` out of the loop as
    /// `HostGitTrustRootIndex(roots: fixed)`.
    @Test func eachPassOfTheFixedPointUsesThatPassRoots() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let control = try scratch.directory("control")
        let sessions = try scratch.directory("sessions")
        let code = try scratch.directory("code")
        let target = try scratch.directory("outside/target")
        try scratch.directory("code/.nucleic/worktrees")
        try scratch.directory("outside/target/.nucleic/worktrees")
        try FileManager.default.createSymbolicLink(atPath: code + "/L", withDestinationPath: target)

        let snapshot = HostGitTrustSnapshot.make(
            projects: [Self.project(code + "/L", sandboxed: true), Self.project(code, sandboxed: true)],
            controlBase: control, sessionsRoot: sessions)
        #expect(snapshot.agentWritableRoots == [control, sessions, code, code + "/.nucleic/worktrees", target])
        #expect(snapshot.recordedCommonDirectories == [code + "/.git"])
        #expect(snapshot.exemptCommonDirectories.isEmpty)
    }

    // MARK: Helpers

    private final class Owner: Sendable {}

    private static func snapshot(_ roots: [String]) -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: roots, exemptCommonDirectories: [])
    }

    private static func roots(_ table: HostGitTrustOwners) -> [String] {
        table.liveUnion()?.agentWritableRoots ?? []
    }

    private static func project(_ root: String, sandboxed: Bool) -> Project {
        Project(
            name: (root as NSString).lastPathComponent, rootPath: root, defaultBranch: "main",
            worktreeBase: nil, sandbox: sandboxed ? ProjectSandbox(enabled: true) : nil, archivedAt: nil)
    }

    /// The folds `body` makes in this task (`HostGitTrustWalk.folded` calls).
    private static func folds(_ body: () -> Void) -> Int {
        let counter = HostGitTrustRootIndex.TestFoldCounter()
        HostGitTrustRootIndex.$testFoldCounter.withValue(counter) { body() }
        return counter.value
    }

    /// `count` sibling roots of fixed width under `base`, and a nested pair.
    private static func perfRoots(base: String, count: Int) -> [String] {
        (0..<count).map { base + String(format: "/r%04d", $0) }
    }

    /// 50+ paths: inside, outside, `/`, the decomposed and upper-case spellings, a sibling with a longer name.
    private static func perfPaths(base: String, count: Int) -> [String] {
        var paths: [String] = ["/", "", base, base + "/r0000x", "/usr/bin", "/nucleic-tests-elsewhere/caf\u{E9}/x"]
        for step in 0..<12 {
            let root = base + String(format: "/r%04d", (step * 37) % count)
            paths += [root, root + "/src/caf\u{E9}", root.uppercased() + "/X", root + "/cafe\u{301}/deep/er/still"]
        }
        return paths
    }

    // MARK: The corpus

    private static let edgeRootSets: [[String]] = [
        [], ["/"], [""], ["/a/b"], ["/a/b/"], ["/A/B"], ["/a/b", "/a"], ["/a", "/a/b"], ["/a/b", "/a/b"], ["/a/b", "/A/b"],
        ["/caf\u{E9}"], ["/cafe\u{301}"], ["/CAFE\u{301}"], ["/caf\u{E9}", "/cafe\u{301}"], ["/\u{17F}rc"], ["/\u{212A}eys"],
        ["/r/x\u{600}"], ["/r"], ["/a/b", "/a/bc"], ["relative/r"], ["//a"], ["/a/./b"], ["/a/../b"], ["/\u{DF}"],
        ["/\u{130}"], ["/\u{3A3}"], ["/\u{3C2}"], ["/", "/a"], ["/a", "/"], ["/x/\u{FFFD}"], ["/n\u{0}l"],
        ["/a b/c"], ["/\u{FB06}"], ["/a/b/c/d/e/f/g/h/i/j"], [String(repeating: "/long", count: 200)],
    ]

    private static let edgePaths: [String] = [
        "", "/", "//", "///", "/a", "/a/", "/a/b", "/a/b/", "/a/b/c", "/a/bc", "/a/bc/d", "/A/b/C", "/a/b//c", "/a//b",
        "/caf\u{E9}", "/caf\u{E9}/x", "/cafe\u{301}/x", "/CAF\u{C9}", "/CAFE\u{301}/y", "/src", "/\u{17F}RC/z", "/SRC",
        "/keys", "/Keys/x", "/\u{212A}EYS", "/r/x\u{600}/y", "/r/x", "/r/\u{301}x", "/r/x\u{600}", "relative/r",
        "relative/r/s", "relative", "a", "/a/./b", "/a/./b/c", "/a/../b", "/a/../b/c", "/b", "/a/b/..", "/a/b/../c",
        "/ss", "/SS", "/\u{DF}", "/i\u{307}", "/I\u{307}", "/\u{130}", "/\u{3C3}", "/\u{3C2}", "/\u{3A3}", "/x/\u{FFFD}",
        "/x/\u{FFFD}/y", "/n\u{0}l", "/n\u{0}l/x", "/a b/c/d", "/\u{FB06}", "/st",
        "/a/b/c/d/e/f/g/h/i/j/k", String(repeating: "/long", count: 200) + "/leaf", String(repeating: "/long", count: 199),
    ]

    private static let alphabet: [String] = [
        "a", "A", "b", "ab", "bc", "\u{E9}", "e\u{301}", "E\u{301}", "\u{C9}", "\u{17F}", "s", "S", "\u{212A}", "k", "K",
        "..", ".", "", "\u{301}x", "x\u{600}", "\u{DF}", "ss", "\u{FB06}", "\u{130}", "i\u{307}", "\u{3A3}", "\u{3C2}",
        "\u{3C3}", "a b", "\u{FFFD}", "Projects", "project\u{17F}", "\u{1F600}",
    ]

    private static func randomComponent(_ generator: inout SeededGenerator) -> String {
        alphabet.randomElement(using: &generator) ?? "a"
    }

    private static func randomPath(_ generator: inout SeededGenerator) -> String {
        let depth = Int.random(in: 0...6, using: &generator)
        var path = (0..<depth).map { _ in randomComponent(&generator) }.joined(separator: "/")
        let roll = Int.random(in: 0..<100, using: &generator)
        if roll < 90 { path = "/" + path }
        if roll % 10 == 3 { path += "/" }
        if roll % 20 == 7 { path = path.replacingOccurrences(of: "/", with: "//") }
        return path
    }

    /// Half from a path of the pool (cut at a component, then maybe respelled or lengthened into a non-component
    /// prefix), half fresh.
    private static func randomRoot(from pool: [String], _ generator: inout SeededGenerator) -> String {
        guard Bool.random(using: &generator), let source = pool.randomElement(using: &generator) else {
            return randomPath(&generator)
        }
        let parts = HostPathBytes.components(source)
        let keep = Int.random(in: 0...parts.count, using: &generator)
        var root = parts.prefix(keep).joined(separator: "/")
        switch Int.random(in: 0..<6, using: &generator) {
        case 0: root = root.uppercased()
        case 1: root = root.decomposedStringWithCanonicalMapping
        case 2: root = root.precomposedStringWithCanonicalMapping
        case 3: root = String(root.dropLast())
        default: break
        }
        return root.isEmpty && Bool.random(using: &generator) ? "/" : root
    }
}

/// Today's loop, copied from `HostGitTrustSnapshot` and `HostGitTrustWalk` (HostGitTypes.swift) before round 6h, as the
/// reference the index must equal. `HostGitTrustWalk.folded` was `HostPathBytes.apfsFoldKey(path).string ?? path`, and
/// `isInside` was `HostPathBytes.isInside`. Not counted by the fold counter (it calls `apfsFoldKey` directly).
private enum TodaysTrustLoop {
    static func folded(_ path: String) -> String {
        HostPathBytes.apfsFoldKey(path).string ?? path
    }

    /// `isInsideAgentWritableRoot`, and `HostGitTrustWalk.isInsideAny(_:roots:)`, and `resolve`'s `belowRoot`.
    static func isInside(_ path: String, roots: [String]) -> Bool {
        let key = folded(path)
        return roots.contains { HostPathBytes.isInside(key, root: folded($0)) }
    }

    /// `isNestedInAnotherRoot` (note the `String` `!=`, as written there).
    static func isNested(_ path: String, roots: [String]) -> Bool {
        let key = folded(path)
        return roots.contains { root in
            let foldedRoot = folded(root)
            return foldedRoot != key && HostPathBytes.isInside(key, root: foldedRoot)
        }
    }

    /// `HostGitLocationResolver.discover`'s outermost root (its fold, `ResolverPath.folded`, is the same function).
    static func outermost(_ path: String, roots: [String]) -> String? {
        let key = folded(path)
        return roots
            .filter { HostPathBytes.isInside(key, root: folded($0)) }
            .min { $0.utf8.count < $1.utf8.count }
    }
}

/// SplitMix64: a fixed sequence for a fixed seed, so the corpus is the same on every run.
private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

/// A fresh folder under the system temporary directory, by its real path (`/private/var/…` on macOS).
private struct Scratch {
    let base: String

    init() throws {
        let raw = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-hostgit-w7-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        guard let resolved = realpath(raw, nil) else { throw CocoaError(.fileNoSuchFile) }
        base = String(cString: resolved)
        free(resolved)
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
