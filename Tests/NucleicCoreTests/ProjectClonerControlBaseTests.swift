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

}
#endif
