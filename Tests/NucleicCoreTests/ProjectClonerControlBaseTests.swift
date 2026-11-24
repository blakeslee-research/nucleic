import Foundation
import Testing

@testable import NucleicCore

/// `ProjectCloner.controlBase` is read once per project summary (through
/// `Project.isNucleicControlled`) and used to ask `FileManager.homeDirectoryForCurrentUser` — a
/// `getpwuid` lookup — every time. `ControlBaseCache` answers from memory and rebuilds only when the
/// `HOME` value it was derived under changes, the same "inputs changed, drop the base" rule
/// `ProjectControlCache` follows.
@Suite("ProjectCloner.controlBase cache")
struct ProjectClonerControlBaseTests {
    /// Counts lookups and lets a test move `HOME`. Both closures are `@Sendable`, so the state sits
    /// behind a lock.
    private final class Seam: @unchecked Sendable {
        private let lock = NSLock()
        private var home: String?
        private var lookups = 0
        init(home: String?) { self.home = home }
        func setHome(_ value: String?) { lock.withLock { home = value } }
        var lookupCount: Int { lock.withLock { lookups } }
        var environmentHome: String? { lock.withLock { home } }
        func lookup() -> String {
            lock.withLock {
                lookups += 1
                return home ?? "/Users/passwd-entry"
            }
        }
    }

    private func cache(_ seam: Seam) -> ProjectCloner.ControlBaseCache {
        ProjectCloner.ControlBaseCache(
            environmentHome: { seam.environmentHome }, lookupHome: { seam.lookup() })
    }

    @Test func answersTheSamePathAsTheDirectComputation() {
        let seam = Seam(home: "/Users/someone")
        let expected = (("/Users/someone" as NSString).appendingPathComponent(".nucleic")
            as NSString).appendingPathComponent("control")
        #expect(cache(seam).base == expected)
        #expect(expected == "/Users/someone/.nucleic/control")
    }

    @Test func looksTheHomeUpOnceAcrossManyCalls() {
        let seam = Seam(home: "/Users/someone")
        let cache = cache(seam)
        for _ in 0..<1000 { #expect(cache.base == "/Users/someone/.nucleic/control") }
        #expect(seam.lookupCount == 1)
    }

    @Test func rebuildsWhenTheHomeEnvironmentValueChanges() {
        let seam = Seam(home: "/Users/one")
        let cache = cache(seam)
        #expect(cache.base == "/Users/one/.nucleic/control")
        seam.setHome("/Users/two")
        #expect(cache.base == "/Users/two/.nucleic/control")
        #expect(cache.base == "/Users/two/.nucleic/control")
        #expect(seam.lookupCount == 2)
        // And back: the cache holds one base, so this is a third lookup, not a stale answer.
        seam.setHome("/Users/one")
        #expect(cache.base == "/Users/one/.nucleic/control")
        #expect(seam.lookupCount == 3)
    }

    @Test func anUnsetHomeIsAKeyToo() {
        let seam = Seam(home: nil)
        let cache = cache(seam)
        #expect(cache.base == "/Users/passwd-entry/.nucleic/control")
        #expect(cache.base == "/Users/passwd-entry/.nucleic/control")
        #expect(seam.lookupCount == 1)
        seam.setHome("/Users/set")
        #expect(cache.base == "/Users/set/.nucleic/control")
        #expect(seam.lookupCount == 2)
    }

    @Test func concurrentReadersAgree() async {
        let seam = Seam(home: "/Users/someone")
        let cache = cache(seam)
        await withTaskGroup(of: String.self) { group in
            for _ in 0..<64 { group.addTask { cache.base } }
            for await base in group { #expect(base == "/Users/someone/.nucleic/control") }
        }
        // A cold race may look up more than once, but never an unbounded number of times.
        #expect(seam.lookupCount >= 1 && seam.lookupCount <= 64)
    }

    @Test func theSharedBaseMatchesTheUncachedDefault() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let expected = ((home as NSString).appendingPathComponent(".nucleic") as NSString)
            .appendingPathComponent("control")
        // The shared cache itself, not `ProjectCloner.controlBase`: in a DEBUG test process the latter
        // answers the test seam first (a temporary folder, `TestProcessGuards`), the cache keeps the
        // home-derived answer. This states what it always did: the shared cache equals the uncached derivation.
        #expect(ProjectCloner.ControlBaseCache.shared.base == expected)
        #expect(ProjectCloner.ControlBaseCache.shared.base == expected)
    }
}

#if DEBUG
/// `ProjectCloner.isControlled` for a path that does not exist yet — the app asks for a Control project's
/// destination before it creates it. Foundation's link resolution keeps `/private/var/…` and a link's own
/// spelling for a path that is not there while it resolves the base (which is), so the two were compared in
/// different spellings. The classification now resolves the deepest ancestor that exists and appends the rest.
@Suite("ProjectCloner.isControlled — paths that do not exist yet")
struct ProjectClonerControlledPathTests {
    /// A fresh folder in the fully resolved spelling (`/private/var/…`, as the file system names it).
    private struct Scratch {
        let root: String
        let real: String      // <root>/real: the control base's target
        let link: String      // <root>/linkbase -> real
        let sibling: String   // <root>/real-other, an existing folder whose name starts with `real`

        init() throws {
            let fm = FileManager.default
            let temporary = realpath(NSTemporaryDirectory(), nil).map { pointer -> String in
                defer { free(pointer) }
                return String(cString: pointer)
            } ?? NSTemporaryDirectory()
            root = temporary + "/nucleic-cl-\(UUID().uuidString)"
            real = root + "/real"
            link = root + "/linkbase"
            sibling = root + "/real-other"
            try fm.createDirectory(atPath: real + "/child", withIntermediateDirectories: true)
            try fm.createDirectory(atPath: sibling + "/repo", withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: link, withDestinationPath: real)
        }

        func remove() { try? FileManager.default.removeItem(atPath: root) }
    }

    private func controlled(_ path: String, base: String) -> Bool {
        ProjectCloner.ControlBaseCache.$testControlBase.withValue(base) {
            let cached = ProjectCloner.isControlled(path)
            let uncached = ProjectCloner.isControlledUncached(path)
            #expect(cached == uncached, "\(path) below \(base): cached \(cached), uncached \(uncached)")
            return uncached
        }
    }

    /// What the classification answered before: both sides through `GitWorktreeManager.canonical`.
    private func formerAnswer(_ path: String, base: String) -> Bool {
        let canon = GitWorktreeManager.canonical(path)
        let top = GitWorktreeManager.canonical(base)
        return canon == top || canon.hasPrefix(top + "/")
    }

    @Test func aMissingPathBelowABaseReachedThroughALinkIsControlled() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        #expect(controlled(scratch.link + "/new/repo", base: scratch.link))
        #expect(controlled(scratch.link + "/a/b/c/d/repo", base: scratch.link))
        // The path reached directly, the base through the link, and the other way round.
        #expect(controlled(scratch.real + "/new/repo", base: scratch.link))
        #expect(controlled(scratch.link + "/new/repo", base: scratch.real))
        // The base itself, and an existing child, whichever spelling.
        #expect(controlled(scratch.link, base: scratch.link))
        #expect(controlled(scratch.link + "/child", base: scratch.link))
    }

    @Test func aMissingPathIsClassifiedInTheSameSpellingWhicheverWayTheTemporaryFolderIsNamed() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        // The shape of the temporary control base the tests redirect to: a base that exists, a path below
        // it that does not, the pair spelled `/private/var/…` and (when that is the spelling) `/var/…`.
        let base = scratch.real
        #expect(controlled(base + "/nucleic-tests-probe/repo", base: base))
        if base.hasPrefix("/private/var/") {
            let short = String(base.dropFirst("/private".count))
            #expect(controlled(short + "/nucleic-tests-probe/repo", base: base))
            #expect(controlled(base + "/nucleic-tests-probe/repo", base: short))
            #expect(controlled(short + "/nucleic-tests-probe/repo", base: short))
        }
    }

    @Test func aSiblingWhoseNameOnlyStartsWithTheBaseNameIsNotControlled() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        // Missing and existing siblings, below the base and below the link to it.
        #expect(!controlled(scratch.real + "-other/new/repo", base: scratch.real))
        #expect(!controlled(scratch.sibling + "/repo", base: scratch.real))
        #expect(!controlled(scratch.sibling, base: scratch.real))
        #expect(!controlled(scratch.link + "-other/repo", base: scratch.link))
        #expect(!controlled(scratch.sibling + "/repo", base: scratch.link))
        // The parent of the base is above it, not under it.
        #expect(!controlled(scratch.root, base: scratch.real))
        #expect(!controlled(scratch.root + "/new/repo", base: scratch.real))
    }

    @Test func aPathThatClimbsOutOfTheBaseWithDotDotIsNotControlled() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        // Existing parts resolve `..` against the real tree: out of the base, so not controlled...
        #expect(!controlled(scratch.link + "/../outside", base: scratch.link))
        #expect(!controlled(scratch.real + "/child/../../outside", base: scratch.real))
        #expect(!controlled(scratch.real + "/../real-other/repo", base: scratch.real))
        // ...and inside the base when they stay in it.
        #expect(controlled(scratch.real + "/child/../new/repo", base: scratch.real))
        // A `..` below the deepest existing ancestor cannot be resolved against a link: refused, even
        // where it would lexically stay inside, and certainly where it climbs out.
        #expect(!controlled(scratch.link + "/new/../../outside", base: scratch.link))
        #expect(!controlled(scratch.real + "/new/../../real-other/repo", base: scratch.real))
        #expect(!controlled(scratch.real + "/new/../repo", base: scratch.real))
        // A base that is itself refused holds nothing.
        #expect(!controlled(scratch.real + "/repo", base: scratch.real + "/new/../x"))
    }

    @Test func anExistingPathGivesWhatItGaveBefore() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let fm = FileManager.default
        let outside = scratch.root + "/outside"
        try fm.createDirectory(atPath: outside, withIntermediateDirectories: true)
        // A link inside the base that leaves it, and one outside that points into it.
        try fm.createSymbolicLink(atPath: scratch.real + "/leaves", withDestinationPath: outside)
        try fm.createSymbolicLink(atPath: outside + "/enters", withDestinationPath: scratch.real + "/child")
        let paths = [
            scratch.real, scratch.real + "/child", scratch.link, scratch.link + "/child",
            scratch.sibling, scratch.sibling + "/repo", scratch.root, outside,
            scratch.real + "/leaves", outside + "/enters",
        ]
        let expected: [String: Bool] = [
            scratch.real: true, scratch.real + "/child": true, scratch.link: true,
            scratch.link + "/child": true, scratch.sibling: false, scratch.sibling + "/repo": false,
            scratch.root: false, outside: false, scratch.real + "/leaves": false, outside + "/enters": true,
        ]
        for base in [scratch.real, scratch.link] {
            for path in paths {
                let answer = controlled(path, base: base)
                #expect(answer == expected[path], "\(path) below \(base): \(answer)")
                #expect(answer == formerAnswer(path, base: base), "\(path) below \(base) differs from the former answer")
            }
        }
    }

    @Test func theResolverKeepsTheMissingTailAndRefusesDotDotThere() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let resolve = ProjectControlCache.defaultResolver
        #expect(resolve(scratch.link) == scratch.real)
        #expect(resolve(scratch.link + "/child") == scratch.real + "/child")
        #expect(resolve(scratch.link + "/new/repo") == scratch.real + "/new/repo")
        #expect(resolve(scratch.link + "/./new//repo/") == scratch.real + "/new/repo")
        #expect(resolve(scratch.link + "/new/../repo") == ProjectControlCache.unresolvable)
        #expect(resolve("/") == "/")
    }
}
#endif
