import Foundation
import Testing

@testable import NucleicCore

/// `ProjectCloner.isControlled` runs from SwiftUI bodies (`Project.isNucleicControlled`), so a
/// path must cost one filesystem canonicalisation, ever — not one per body evaluation.
@Suite("ProjectControlCache — isControlled without a filesystem walk per call")
struct ProjectControlCacheTests {
    /// Counts resolver calls per path; resolves through `canonicalise` (identity by default).
    final class CountingResolver: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        private let canonicalise: @Sendable (String) -> String

        init(canonicalise: @escaping @Sendable (String) -> String = { $0 }) {
            self.canonicalise = canonicalise
        }

        var resolver: ProjectControlCache.Resolver {
            { [self] path in
                lock.withLock { counts[path, default: 0] += 1 }
                return canonicalise(path)
            }
        }

        func calls(for path: String) -> Int { lock.withLock { counts[path] ?? 0 } }
        var total: Int { lock.withLock { counts.values.reduce(0, +) } }
    }

    private let base = "/Users/test/.nucleic/control"

    @Test func hitReturnsWithoutTouchingTheResolver() {
        let counting = CountingResolver()
        let cache = ProjectControlCache(resolver: counting.resolver)
        let repo = base + "/repo"

        #expect(cache.isControlled(repo, controlBase: base))
        // base + the path, once each
        #expect(counting.total == 2)

        for _ in 0..<500 { #expect(cache.isControlled(repo, controlBase: base)) }
        #expect(counting.total == 2)
        #expect(counting.calls(for: repo) == 1)
        #expect(counting.calls(for: base) == 1)
    }

    @Test func negativeAnswersAreCachedToo() {
        let counting = CountingResolver()
        let cache = ProjectControlCache(resolver: counting.resolver)
        let elsewhere = "/Users/test/code/repo"

        #expect(!cache.isControlled(elsewhere, controlBase: base))
        let afterFirst = counting.total
        for _ in 0..<100 { #expect(!cache.isControlled(elsewhere, controlBase: base)) }
        #expect(counting.total == afterFirst)
    }

    @Test func theControlBaseResolvesOnceAcrossManyPaths() {
        let counting = CountingResolver()
        let cache = ProjectControlCache(resolver: counting.resolver)

        for index in 0..<20 { _ = cache.isControlled(base + "/repo-\(index)", controlBase: base) }

        #expect(counting.calls(for: base) == 1)
        #expect(counting.total == 21)
    }

    @Test func aSiblingSharingTheBasePrefixIsNotControlled() {
        let cache = ProjectControlCache(resolver: CountingResolver().resolver)
        #expect(cache.isControlled(base, controlBase: base))
        #expect(cache.isControlled(base + "/a/b", controlBase: base))
        #expect(!cache.isControlled(base + "-other/repo", controlBase: base))
    }

    @Test func aNewPathForTheSameProjectIsANewKey() {
        // A project moving into (or out of) the control directory changes `rootPath`.
        let counting = CountingResolver()
        let cache = ProjectControlCache(resolver: counting.resolver)
        let outside = "/Users/test/code/repo"
        let inside = base + "/repo"

        #expect(!cache.isControlled(outside, controlBase: base))
        #expect(cache.isControlled(inside, controlBase: base))
        #expect(!cache.isControlled(outside, controlBase: base))
        #expect(counting.calls(for: outside) == 1)
        #expect(counting.calls(for: inside) == 1)
    }

    @Test func changingTheControlBaseDropsEveryAnswer() {
        let counting = CountingResolver()
        let cache = ProjectControlCache(resolver: counting.resolver)
        let repo = base + "/repo"
        let otherBase = "/Users/other/.nucleic/control"

        #expect(cache.isControlled(repo, controlBase: base))
        #expect(!cache.isControlled(repo, controlBase: otherBase))
        #expect(cache.isControlled(repo, controlBase: base))
        #expect(counting.calls(for: repo) == 3)
    }

    @Test func invalidatingOnePathReResolvesOnlyThatPath() {
        let counting = CountingResolver()
        let cache = ProjectControlCache(resolver: counting.resolver)
        let one = base + "/one"
        let two = base + "/two"
        _ = cache.isControlled(one, controlBase: base)
        _ = cache.isControlled(two, controlBase: base)

        cache.invalidate(path: one)
        _ = cache.isControlled(one, controlBase: base)
        _ = cache.isControlled(two, controlBase: base)

        #expect(counting.calls(for: one) == 2)
        #expect(counting.calls(for: two) == 1)
        #expect(counting.calls(for: base) == 1)
    }

    @Test func invalidateAllReReadsAFlippedLink() {
        // The same path string, but what it resolves to changes (a retargeted symlink).
        let target = LockedString(base + "/repo")
        let cache = ProjectControlCache(resolver: { path in
            path == "/Users/test/link" ? target.value : path
        })
        #expect(cache.isControlled("/Users/test/link", controlBase: base))

        target.value = "/Users/test/code/repo"
        // Still the remembered answer: a body never goes back to the filesystem...
        #expect(cache.isControlled("/Users/test/link", controlBase: base))
        // ...until the owner of the change says the link moved.
        cache.invalidateAll()
        #expect(!cache.isControlled("/Users/test/link", controlBase: base))
    }

    @Test func theTableIsBounded() {
        let cache = ProjectControlCache(resolver: CountingResolver().resolver)
        for index in 0..<(ProjectControlCache.capacity + 50) {
            _ = cache.isControlled("/tmp/p-\(index)", controlBase: base)
        }
        #expect(cache.count <= ProjectControlCache.capacity)
        #expect(!cache.isControlled("/tmp/p-0", controlBase: base))
    }

    @Test func concurrentReadersAgree() async {
        let counting = CountingResolver()
        let cache = ProjectControlCache(resolver: counting.resolver)
        let repo = base + "/repo"
        _ = cache.isControlled(repo, controlBase: base)
        let before = counting.total

        let answers = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<64 { group.addTask { cache.isControlled(repo, controlBase: base) } }
            return await group.reduce(into: []) { $0.append($1) }
        }

        #expect(answers.allSatisfy { $0 })
        #expect(counting.total == before)
    }

    // MARK: - Through the real resolver and a real symlink

    @Test func aSymlinkedRootResolvesOnceThroughTheRealFilesystem() throws {
        let fm = FileManager.default
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("nucleic-control-cache-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: scratch) }
        let controlDir = scratch.appendingPathComponent("control")
        let repo = controlDir.appendingPathComponent("repo")
        let link = scratch.appendingPathComponent("link-to-repo")
        try fm.createDirectory(at: repo, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: repo)

        let counting = CountingResolver(canonicalise: ProjectControlCache.defaultResolver)
        let cache = ProjectControlCache(resolver: counting.resolver)

        #expect(cache.isControlled(link.path, controlBase: controlDir.path))
        for _ in 0..<100 { #expect(cache.isControlled(link.path, controlBase: controlDir.path)) }

        #expect(counting.calls(for: link.path) == 1)
        #expect(counting.calls(for: controlDir.path) == 1)
    }

    @Test func projectIsNucleicControlledAgreesWithTheUncachedAnswer() {
        let inside = (ProjectCloner.controlBase as NSString).appendingPathComponent("cache-probe")
        let outside = "/tmp/nucleic-cache-probe-outside"
        for path in [inside, outside] {
            let project = Project(name: "p", rootPath: path, defaultBranch: "main")
            #expect(project.isNucleicControlled == ProjectCloner.isControlledUncached(path))
            // Second read comes from the cache and must agree.
            #expect(project.isNucleicControlled == ProjectCloner.isControlledUncached(path))
        }
        #expect(Project(name: "p", rootPath: inside, defaultBranch: "main").isNucleicControlled)
        #expect(!Project(name: "p", rootPath: outside, defaultBranch: "main").isNucleicControlled)
    }
}

private final class LockedString: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String
    init(_ value: String) { stored = value }
    var value: String {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
