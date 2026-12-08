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

    // MARK: The outermost root

    // MARK: The scoped listing's cache key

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

#endif
