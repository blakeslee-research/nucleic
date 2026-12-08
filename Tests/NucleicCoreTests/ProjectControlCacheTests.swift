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

    @Test func aSiblingSharingTheBasePrefixIsNotControlled() {
        let cache = ProjectControlCache(resolver: CountingResolver().resolver)
        #expect(cache.isControlled(base, controlBase: base))
        #expect(cache.isControlled(base + "/a/b", controlBase: base))
        #expect(!cache.isControlled(base + "-other/repo", controlBase: base))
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

    // MARK: - Through the real resolver and a real symlink

}
