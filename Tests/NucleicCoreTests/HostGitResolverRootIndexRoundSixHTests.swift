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

// Round 6h, writer wiring-C (`.orchestra-notes/h3-6h-wiring-c.md`): the location resolver's link-free walk
// (`ResolverWalk.linkFree`), `discover`'s outermost root and the scoped user listing's cache key now read the trust
// snapshot's root index (`HostGitTrustRootIndex`, W7) instead of folding or sorting every agent-writable root on every
// call. A pure optimisation: these tests prove the answers are the old ones (the old walk and the old key expression are
// copied below as the reference) and count folds instead of measuring time. Every count is task-local. Everything on disk
// lives in a fresh temporary folder; real git runs only there, with no system or global configuration.

#if DEBUG && !os(Windows)
@Suite("Host git resolver, round 6h: the walk, the outermost root and the listing key read the root index", .hostGitTestTrust)
struct HostGitResolverRootIndexRoundSixHTests {
    // MARK: The walk

    /// A table of (roots, path on disk): plain folders, a link below a root (absolute and relative), a link above every
    /// root (followed, also into a root), a regular file and a missing name below and above a root, a root equal to the
    /// walked prefix, nested roots in both orders, a root spelled in another letter case and in the other Unicode normal
    /// form, a root that is a byte prefix but no path prefix, a root with a trailing `/`, the root `/`, an empty root, no
    /// roots, and 400 roots. Each path walked by the new code (`HostGitLocationResolver.linkFreePath`, through the index)
    /// equals the old walk's answer (`PreRoundWalk`, folding every root at every prefix).
    /// Revert that fails it: in `ResolverWalk.linkFree`, `let belowRoot = index.contains(prefix)` →
    /// `let belowRoot = index.containsStrictly(prefix)` (a link directly below a root, at the prefix equal to it, is then
    /// followed).
    @Test func theWalkThroughTheIndexAnswersAsTheOldWalkOnEveryCase() throws {
        let scratch = try WiringCScratch()
        defer { scratch.remove() }
        let base = scratch.base
        try scratch.directory("plain/a/b/c")
        try scratch.directory("elsewhere/x")
        try scratch.directory("root1/inner/deep")
        try scratch.directory("caf\u{E9}")
        try scratch.link("root1/lnk", to: base + "/elsewhere")
        try scratch.link("root1/rel", to: "../elsewhere")
        try scratch.link("root1/inner/up", to: "../../plain")
        try scratch.link("caf\u{E9}/lnk", to: base + "/elsewhere")
        try scratch.link("up", to: base + "/elsewhere")
        try scratch.link("into", to: base + "/root1")
        try scratch.file("root1/file")
        try scratch.file("plain/file")

        let many = WiringCPerf.roots(count: 399) + [base + "/root1"]
        let rootSets: [[String]] = [
            [],
            [base + "/root1"],
            [base + "/root1", base + "/root1/inner"],
            [base + "/root1/inner", base + "/root1"],
            [base + "/root1/inner"],
            [base + "/ROOT1"],
            [base + "/roo"],
            [base + "/root1/"],
            ["/"],
            [""],
            [base + "/elsewhere"],
            [base + "/cafe\u{301}"],
            [base + "/caf\u{E9}"],
            [base + "/plain", base + "/root1/inner"],
            [base],
            many,
        ]
        let paths: [String] = [
            "/",
            base,
            base + "/plain/a/b/c",
            base + "/plain/a/missing/t",
            base + "/plain/file",
            base + "/plain/file/x",
            base + "/root1",
            base + "/root1/inner/deep",
            base + "/root1/inner/up/a",
            base + "/root1/lnk/x",
            base + "/root1/rel/x",
            base + "/root1/file",
            base + "/root1/file/x",
            base + "/root1/missing",
            base + "/root1/missing/deeper",
            base + "/root1/inner/../lnk/x",
            base + "/root1/./inner//deep",
            base + "/up/x",
            base + "/up/missing",
            base + "/into/inner",
            base + "/into/lnk/x",
            base + "/caf\u{E9}/lnk/x",
            base + "/cafe\u{301}/lnk/x",
            base + "/elsewhere/x",
            base + "/rootx/missing",
        ]
        var compared = 0
        for roots in rootSets {
            let trust = HostGitTrustSnapshot(
                recordedCommonDirectories: [], agentWritableRoots: roots, exemptCommonDirectories: [])
            for path in paths {
                let new = HostGitLocationResolver.linkFreePath(path, trust: trust)
                let old = PreRoundWalk.linkFreePath(path, roots: roots)
                #expect(new == old, "roots \(roots.count) (first \(roots.first ?? "-")), path \(path)")
                compared += 1
            }
        }
        #expect(compared == rootSets.count * paths.count)

        // Spot checks, so that the table cannot pass with both sides wrong in the same way.
        let rootOnly = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [base + "/root1"], exemptCommonDirectories: [])
        let noRoots = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])
        #expect(HostGitLocationResolver.linkFreePath(base + "/root1/lnk/x", trust: rootOnly) == nil)
        #expect(HostGitLocationResolver.linkFreePath(base + "/root1/lnk/x", trust: noRoots) == base + "/elsewhere/x")
        #expect(HostGitLocationResolver.linkFreePath(base + "/up/x", trust: rootOnly) == base + "/elsewhere/x")
        #expect(HostGitLocationResolver.linkFreePath(base + "/into/lnk/x", trust: rootOnly) == nil)
        #expect(HostGitLocationResolver.linkFreePath(base + "/root1/missing", trust: rootOnly) == nil)
        #expect(HostGitLocationResolver.linkFreePath(base + "/plain/a/missing/t", trust: rootOnly)
            == base + "/plain/a/missing/t")
    }

    // MARK: Folds per call

    /// `resolve` (step 3's walk and `discover`, then steps 4 to 7) on a small real repository inside a root costs the same
    /// number of folds with 4 roots and with 400 (before: every walk folded every root at every component).
    /// Revert that fails it (one statement, `HostGitLocationResolver.swift`, `discover`): `let outermost =
    /// trust.outermostAgentWritableRoot(containing: canonical)` → the old `let folded = ResolverPath.folded(canonical)` /
    /// `trust.agentWritableRoots.filter { ResolverPath.isInside(folded, root: ResolverPath.folded($0)) }.min { … }` (R + 1
    /// folds). For the walk (`linkFreePath`'s count below): inside `ResolverWalk.linkFree`, `let belowRoot =
    /// index.contains(prefix)` → a loop folding every root (needs the roots: `trust.agentWritableRoots` handed back to the
    /// walk, so the signature and the callers' arguments too, not one edit).
    @Test func aResolveCostsTheSameFoldsWithFourRootsAndWithFourHundred() throws {
        let scratch = try WiringCScratch()
        defer { scratch.remove() }
        let root = try scratch.directory("agent")
        let repo = try scratch.directory("agent/repo")
        try WiringCGit.run(["init", "-q", "-b", "main", repo], in: repo)
        try WiringCGit.run(["commit", "-q", "--allow-empty", "-m", "initial"], in: repo)

        var perSize: [Int] = []
        for count in [4, 400] {
            let trust = HostGitTrustSnapshot(
                recordedCommonDirectories: [repo + "/.git"],
                agentWritableRoots: [root] + WiringCPerf.roots(count: count - 1),
                exemptCommonDirectories: [])
            var result: Result<HostGitLocation?, HostGitLocationRefusal> = .success(nil)
            let folds = WiringCPerf.folds {
                result = HostGitLocationResolver.resolve(
                    cwd: repo, args: ["status"], callerEnvironment: [:], trust: trust)
            }
            guard case .success(.some(let location)) = result else {
                Issue.record("\(count) roots: \(result)")
                return
            }
            #expect(location.workTree == repo)
            #expect(folds > 0, "the walk's folds go through the counted fold")
            perSize.append(folds)
        }
        #expect(perSize[0] == perSize[1], "4 roots: \(perSize[0]) folds; 400 roots: \(perSize[1]) folds")
        // The walk alone (`linkFreePath`, one walk): the same at both sizes too.
        var walkFolds: [Int] = []
        for count in [4, 400] {
            let trust = HostGitTrustSnapshot(
                recordedCommonDirectories: [], agentWritableRoots: [root] + WiringCPerf.roots(count: count - 1),
                exemptCommonDirectories: [])
            walkFolds.append(WiringCPerf.folds { _ = HostGitLocationResolver.linkFreePath(repo, trust: trust) })
        }
        #expect(walkFolds[0] == walkFolds[1], "\(walkFolds)")
        // One fold per prefix walked: `/`, then each component of `repo` but the last.
        let components = HostPathBytes.lexicalComponents(repo)?.count ?? 0
        #expect(walkFolds[0] == components, "\(walkFolds[0]) folds for \(components) components")
    }

    /// Secondary guard, a ratio and never an absolute time: resolving the same repository against 400 roots takes less
    /// than 10 times as long as against 4 (before: the walks folded every root). Minimum of 5 interleaved rounds, so a
    /// loaded machine slows both sides.
    /// TIMING RATIO, NOT A GATING PROOF (round 6i, review Y, Y-T2; class T: factor 3 → 10, as 6i-W0's twin in
    /// HostGitTrustRoundSixHTests): a loaded Mac can flip a ratio. The fold-count tests above are the proofs; this one is
    /// out of the proof set.
    /// Revert that fails it (usually): the same as above.
    @Test func resolvingAgainstFourHundredRootsCostsAboutWhatFourCost() throws {
        let scratch = try WiringCScratch()
        defer { scratch.remove() }
        let root = try scratch.directory("agent")
        let repo = try scratch.directory("agent/repo")
        try WiringCGit.run(["init", "-q", "-b", "main", repo], in: repo)
        try WiringCGit.run(["commit", "-q", "--allow-empty", "-m", "initial"], in: repo)
        func trust(_ count: Int) -> HostGitTrustSnapshot {
            HostGitTrustSnapshot(
                recordedCommonDirectories: [repo + "/.git"],
                agentWritableRoots: [root] + WiringCPerf.roots(count: count - 1), exemptCommonDirectories: [])
        }
        let small = trust(4)
        let large = trust(400)
        func round(_ snapshot: HostGitTrustSnapshot) -> Duration {
            let clock = ContinuousClock()
            var located = 0
            let elapsed = clock.measure {
                for _ in 0..<20 {
                    let result = HostGitLocationResolver.resolve(
                        cwd: repo, args: ["status"], callerEnvironment: [:], trust: snapshot)
                    if case .success(.some) = result { located += 1 }
                }
            }
            #expect(located == 20)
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

    // MARK: The outermost root

    /// `discover`'s outermost root, now `trust.outermostAgentWritableRoot(containing:)`, against the old filter-then-min:
    /// nested roots in both orders, ties in byte count (the first in the list wins, as `min` kept it), a root spelled in
    /// another case or normal form, a byte prefix that is no path prefix, `/`, an empty root, no roots.
    /// Revert that fails it: in `HostGitTrustRootIndex.outermostRoot(containing:)`, `left < right` → `left > right` (the
    /// last of equal byte counts wins).
    @Test func theOutermostRootIsTheOldFilterThenMin() {
        let cases: [([String], [String])] = [
            (["/n", "/n/m"], ["/n/m/x", "/n/m", "/n", "/nm", "/n/mx"]),
            (["/n/m", "/n"], ["/n/m/x", "/n/m", "/n"]),
            (["/t/ab", "/T/AB"], ["/t/ab/c", "/T/AB", "/t/Ab"]),
            (["/T/AB", "/t/ab"], ["/t/ab/c"]),
            (["/p/ab", "/p/cd", "/p"], ["/p/ab/x", "/p/cd", "/p/ef"]),
            (["/c/caf\u{E9}", "/c/cafe\u{301}"], ["/c/caf\u{E9}/x", "/c/cafe\u{301}/x", "/C/CAF\u{C9}"]),
            (["/c/cafe\u{301}", "/c/caf\u{E9}"], ["/c/caf\u{E9}/x"]),
            (["/r/abc", "/r/ab"], ["/r/abc/x", "/r/ab/x", "/r/abd"]),
            (["/"], ["/", "/a/b", ""]),
            (["", "/a"], ["/a/b", "", "/"]),
            (["/a/", "/a"], ["/a", "/a/", "/a//b", "/a/b"]),
            ([], ["/a", "/"]),
        ]
        for (roots, paths) in cases {
            let trust = HostGitTrustSnapshot(
                recordedCommonDirectories: [], agentWritableRoots: roots, exemptCommonDirectories: [])
            for path in paths {
                let new = trust.outermostAgentWritableRoot(containing: path)
                let old = PreRoundWalk.outermost(path, roots: roots)
                #expect(HostPathBytes.same(new, old), "roots \(roots), path \(path): \(new ?? "nil") vs \(old ?? "nil")")
            }
        }
        // Spelled out: nested roots give the shorter; a tie gives the first.
        let nested = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: ["/n/m", "/n"], exemptCommonDirectories: [])
        #expect(nested.outermostAgentWritableRoot(containing: "/n/m/x") == "/n")
        let tie = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: ["/T/AB", "/t/ab"], exemptCommonDirectories: [])
        #expect(HostPathBytes.same(tie.outermostAgentWritableRoot(containing: "/t/ab/c"), "/T/AB"))
    }

    /// On disk: a real repository at the outer root and a chat folder inside the inner root, roots listed inner first. The
    /// outermost root is the outer one, so the look above it finds no `.git` and the miss is `noRepository`; were the inner
    /// root taken, the repository's `.git` between them would make it `unsupportedLayout`. The same with the outer root
    /// first, and the old answer computed by the copy agrees.
    /// Revert that fails it: in `discover`, `trust.outermostAgentWritableRoot(containing: canonical)` →
    /// `trust.agentWritableRoots.first { HostPathBytes.isInside(canonical, root: $0) }` (the first match, not the shortest:
    /// with the inner root listed first the look above it meets the outer repository's `.git`).
    @Test func nestedRootsClassifyAMissAsBefore() throws {
        let scratch = try WiringCScratch()
        defer { scratch.remove() }
        let outer = try scratch.directory("outer")
        let inner = try scratch.directory("outer/inner")
        let chat = try scratch.directory("outer/inner/chat")
        try WiringCGit.run(["init", "-q", "-b", "main", outer], in: outer)
        for roots in [[inner, outer], [outer, inner]] {
            #expect(PreRoundWalk.outermost(chat, roots: roots) == outer)
            let trust = HostGitTrustSnapshot(
                recordedCommonDirectories: [outer + "/.git"], agentWritableRoots: roots, exemptCommonDirectories: [])
            let result = HostGitLocationResolver.resolve(cwd: chat, args: ["status"], callerEnvironment: [:], trust: trust)
            #expect(result == .failure(.noRepository), "\(roots): \(result)")
        }
    }

    // MARK: The scoped listing's cache key

    /// `HostGitTrustRootIndex.rootsKey` (built once per snapshot, read by `HostGitReadRepository.userScopeListing`) has
    /// the bytes of the expression that call built on every listing before: the roots sorted by UTF-8 bytes, joined by
    /// NUL. Unsorted input, duplicates, the two Unicode normal forms (different bytes, `==` equal), letter case, bytes vs
    /// `String` order, `/`, an empty root, a trailing `/`, an empty list, 400 roots; through every way a snapshot is made
    /// here (the public initialiser, `initial`, `withCommonDirectories`).
    /// Revert that fails it: in `HostGitTrustRootIndex.init(roots:)`, `.joined(separator: "\u{0}")` →
    /// `.joined(separator: "\n")`, or drop the `.sorted { … }`.
    @Test func theRootsKeyHasTheOldExpressionsBytes() throws {
        let lists: [[String]] = [
            [],
            ["/a"],
            ["/b", "/a", "/c"],
            ["/a", "/a", "/b", "/a"],
            ["/c/caf\u{E9}", "/c/cafe\u{301}"],
            ["/c/cafe\u{301}", "/c/caf\u{E9}", "/c/caf\u{E9}"],
            ["/Z", "/a", "/\u{E9}", "/z", "/e\u{301}"],
            ["/", "", "/a/", "/a"],
            ["/r/\u{1F600}", "/r/\u{FFFD}", "/r/~"],
            Array(WiringCPerf.roots(count: 400).reversed()),
        ]
        for roots in lists {
            let old = Array(PreRoundWalk.rootsKey(roots).utf8)
            #expect(Array(HostGitTrustRootIndex(roots: roots).rootsKey.utf8) == old, "\(roots.prefix(4))")
            let trust = HostGitTrustSnapshot(
                recordedCommonDirectories: [], agentWritableRoots: roots, exemptCommonDirectories: [])
            #expect(Array(trust.rootIndex.rootsKey.utf8) == old)
            let rebuilt = trust.withCommonDirectories(recorded: ["/x/.git"], exempt: [])
            #expect(Array(rebuilt.rootIndex.rootsKey.utf8) == old)
        }
        // The two normal forms: `==` equal lists, different keys (as before: the cache compared bytes).
        #expect(PreRoundWalk.rootsKey(["/c/caf\u{E9}"]) == PreRoundWalk.rootsKey(["/c/cafe\u{301}"]))
        #expect(Array(HostGitTrustRootIndex(roots: ["/c/caf\u{E9}"]).rootsKey.utf8)
            != Array(HostGitTrustRootIndex(roots: ["/c/cafe\u{301}"]).rootsKey.utf8))

        let scratch = try WiringCScratch()
        defer { scratch.remove() }
        let control = try scratch.directory("control")
        let sessions = try scratch.directory("sessions")
        let initial = HostGitTrustSnapshot.initial(controlBase: control, sessionsRoot: sessions)
        #expect(Array(initial.rootIndex.rootsKey.utf8) == Array(PreRoundWalk.rootsKey(initial.agentWritableRoots).utf8))
    }
}

// MARK: - The old code, as the reference

/// The resolver's walk, outermost root and listing key as they were before this round (`HostGitLocationResolver.swift`
/// `ResolverWalk.linkFree(_:roots:)` and `discover`; `HostGitReadRepository.userScopeListing`), copied. Its fold calls
/// `apfsFoldKey` directly, so the fold counter never sees it. `entry(at:)` is `ResolverFiles.entry(at:)` for the kinds the
/// tests make (folders, regular files, links with UTF-8 targets, missing names).
private enum PreRoundWalk {
    static func folded(_ path: String) -> String {
        HostPathBytes.apfsFoldKey(path).string ?? path
    }

    static func path(_ components: [String]) -> String {
        "/" + components.joined(separator: "/")
    }

    /// `HostGitLocationResolver.linkFreePath`: `ResolverPath.lexical` (absolute paths only here), then the walk.
    static func linkFreePath(_ path: String, roots: [String]) -> String? {
        guard let lexical = HostPathBytes.lexicalComponents(path).map({ Self.path($0) }) else { return nil }
        return linkFree(lexical, roots: roots)
    }

    static func linkFree(_ lexicalPath: String, roots: [String]) -> String? {
        var built: [String] = []
        guard let start = HostPathBytes.lexicalComponents(lexicalPath) else { return nil }
        var pending = Array(start.reversed())
        var links = 0
        let foldedRoots = roots.map(folded)
        while let component = pending.popLast() {
            if HostPathBytes.same(component, ".") || component.isEmpty { continue }
            if HostPathBytes.same(component, "..") {
                if !built.isEmpty { built.removeLast() }
                continue
            }
            let prefix = path(built)
            let key = folded(prefix)
            let belowRoot = foldedRoots.contains { HostPathBytes.isInside(key, root: $0) }
            switch entry(at: path(built + [component])) {
            case .directory:
                built.append(component)
            case .link(let target):
                guard !belowRoot, let target, !target.isEmpty, !HostPathBytes.containsNUL(target) else { return nil }
                links += 1
                guard links <= 32 else { return nil }
                if target.utf8.first == HostPathBytes.slash { built.removeAll() }
                pending.append(contentsOf: HostPathBytes.components(target, omittingEmpty: true).reversed())
            case .regular, .other, .missing:
                if belowRoot { return nil }
                built.append(component)
            }
        }
        return path(built)
    }

    /// `discover`'s outermost root.
    static func outermost(_ path: String, roots: [String]) -> String? {
        let key = folded(path)
        return roots
            .filter { HostPathBytes.isInside(key, root: folded($0)) }
            .min { $0.utf8.count < $1.utf8.count }
    }

    /// `userScopeListing`'s `rootsKey`.
    static func rootsKey(_ roots: [String]) -> String {
        roots.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
            .joined(separator: "\u{0}")
    }

    enum Kind {
        case directory, regular, other, missing
        case link(String?)
    }

    static func entry(at path: String) -> Kind {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            return (errno == ENOENT || errno == ENOTDIR) ? .missing : .other
        }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            return .directory
        case S_IFREG:
            return .regular
        case S_IFLNK:
            return .link(try? FileManager.default.destinationOfSymbolicLink(atPath: path))
        default:
            return .other
        }
    }
}

// MARK: - Helpers

private enum WiringCPerf {
    /// `count` sibling roots of fixed width under a folder that does not exist (only their names are compared).
    static func roots(count: Int) -> [String] {
        let base = "/nucleic-tests-6hwc-perf-roots"
        return (0..<count).map { base + String(format: "/r%04d", $0) }
    }

    /// The folds `body` makes in this task (`HostGitTrustWalk.folded` and `ResolverPath.folded` calls).
    static func folds(_ body: () -> Void) -> Int {
        let counter = HostGitTrustRootIndex.TestFoldCounter()
        HostGitTrustRootIndex.$testFoldCounter.withValue(counter) { body() }
        return counter.value
    }
}

/// A fresh folder under the system temporary directory, by its real path (`/private/var/…` on macOS).
private struct WiringCScratch {
    let base: String

    init() throws {
        let raw = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6hwc-\(UUID().uuidString)")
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

    func link(_ relative: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: base + "/" + relative, withDestinationPath: target)
    }

    func file(_ relative: String) throws {
        try Data("x\n".utf8).write(to: URL(fileURLWithPath: base + "/" + relative))
    }
}

/// Real git in a scratch folder, with no system or global configuration.
private enum WiringCGit {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func run(_ args: [String], in directory: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "git", "-c", "user.name=Nucleic Test", "-c", "user.email=test@nucleic.invalid",
            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "-c", "init.defaultBranch=main",
        ] + args
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(description: "git \(args.first ?? "") exited \(process.terminationStatus)")
        }
    }
}
#endif
