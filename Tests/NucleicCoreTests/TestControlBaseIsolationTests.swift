import Foundation
import Testing

@testable import NucleicCore

// The tripwire for "no test creates, changes or removes anything under the user's real control base". The app keeps
// its Control projects in `~/.nucleic/control` (`ProjectCloner.controlBase`); the tests used to create repositories
// there (`GitTestRepo(controlled: true)`) and the landing's code removes and repairs things below repositories.
// `TestProcessGuards.install()` now points `ProjectCloner.controlBase` at a fresh temporary folder through the DEBUG seam
// `ProjectCloner.ControlBaseCache.testProcessDefault` (and a test may bind `testControlBase` for its own task), the same
// way `NucleicPaths.testDataRoot` and `NUCLEIC_DATA_DIR` keep the data root out of Application Support
// (`TestDataRootIsolationTests`). Deliberately no suite trait: a trait that scoped a base of its own would hide the
// process default from these tests.
#if DEBUG
@Suite("Test control base isolation")
struct TestControlBaseIsolationTests {
    private static func resolved(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return (path as NSString).standardizingPath }
        defer { free(real) }
        return String(cString: real)
    }

    private static func isBeneath(_ path: String, _ ancestor: String) -> Bool {
        let child = resolved(path)
        let top = resolved(ancestor)
        return child == top || child.hasPrefix(top.hasSuffix("/") ? top : top + "/")
    }

    /// Every spelling of the user's home folder a product or a test could derive the real `.nucleic` from.
    private static var homes: [String] {
        var homes = [NSHomeDirectory(), FileManager.default.homeDirectoryForCurrentUser.path]
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir { homes.append(String(cString: dir)) }
        return homes
    }

    private static func mode(of path: String) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue
    }

    // MARK: - The process default

    /// Protects `TestProcessGuards.isolateControlBase()` (it ran, from `install()`, before this read) and
    /// `ProjectCloner.controlBase`'s DEBUG branch (it answers the seam, not the home-derived cache).
    @Test("theControlBaseLiesInTheTemporaryDirectoryAndNotUnderHome")
    func theControlBaseLiesInTheTemporaryDirectoryAndNotUnderHome() throws {
        TestProcessGuards.install()
        let base = ProjectCloner.controlBase

        for home in Self.homes {
            let realNucleic = (home as NSString).appendingPathComponent(".nucleic")
            #expect(!Self.isBeneath(base, realNucleic), "control base \(base) is under \(realNucleic)")
            #expect(!Self.isBeneath(base, home) || Self.isBeneath(base, FileManager.default.temporaryDirectory.path),
                    "control base \(base) is in the home folder \(home), outside the temporary directory")
        }
        // Not the home-derived answer the cache still gives (that is what the seam replaces).
        #expect(base != ProjectCloner.ControlBaseCache.shared.base)
        #expect(Self.isBeneath(base, FileManager.default.temporaryDirectory.path), "\(base) is not under the temporary directory")

        // Made by the guard: a folder, mode 0700, in the spelling the file system gives it (`/private/var`, not `/var`).
        let owned = try #require(TestProcessGuards.ownedControlBase)
        #expect(owned.path == base)
        #expect(Self.resolved(base) == base, "the redirected base is not in the fully resolved spelling")
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: base, isDirectory: &isDirectory) && isDirectory.boolValue)
        #expect(Self.mode(of: base) == 0o700)
        // Beside the temporary data root when the guard made that one too.
        if let dataRoot = TestProcessGuards.ownedDataRoot {
            #expect(owned.deletingLastPathComponent().path == Self.resolved(dataRoot.deletingLastPathComponent().path))
        }

        // The classification the product makes follows the same base: below it controlled, the real one not.
        #expect(ProjectCloner.isControlled(base))
        #expect(ProjectCloner.isControlled(base + "/nucleic-tests-probe/repo"))
        #expect(!ProjectCloner.isControlled(ProjectCloner.ControlBaseCache.shared.base + "/nucleic-tests-probe/repo"))
        #expect(!ProjectCloner.isControlled(base + "-other/repo"))
    }

    /// Protects `GitTestRepo.requireRedirectedControlBase` (what makes a fixture that would write to the real place
    /// fail instead). Pure: it names paths and reads them (`realpath`); it creates nothing, below the real base or anywhere.
    @Test("aControlledFixtureBelowTheRealNucleicFolderIsRefused")
    func aControlledFixtureBelowTheRealNucleicFolderIsRefused() {
        TestProcessGuards.install()
        let realBase = ProjectCloner.ControlBaseCache.shared.base
        let realContainer = (realBase as NSString).appendingPathComponent("nucleic-tests-refused-\(UUID().uuidString)")

        // The redirected base is in force: a container named below the real base is not below it.
        #expect(throws: GitTestRepo.ControlledFixtureRefused.self) {
            try GitTestRepo.requireRedirectedControlBase(parent: realBase, container: realContainer)
        }
        // Even when the real base is the one bound (the home check, not the "below the base" check, refuses).
        ProjectCloner.ControlBaseCache.$testControlBase.withValue(realBase) {
            #expect(throws: GitTestRepo.ControlledFixtureRefused.self) {
                try GitTestRepo.requireRedirectedControlBase(parent: realBase, container: realContainer)
            }
        }
        // A container that is not a direct child of the base it names is refused too.
        let base = ProjectCloner.controlBase
        #expect(throws: GitTestRepo.ControlledFixtureRefused.self) {
            try GitTestRepo.requireRedirectedControlBase(
                parent: base, container: (base as NSString).appendingPathComponent("a/b"))
        }
        // The honest case passes.
        #expect(throws: Never.self) {
            try GitTestRepo.requireRedirectedControlBase(
                parent: base, container: (base as NSString).appendingPathComponent("nucleic-tests-ok"))
        }
    }

    // MARK: - The task-local override

    // MARK: - Source pins

    private static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // NucleicCoreTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // repository root

    private static func code(of relative: String) throws -> [(number: Int, text: String)] {
        let text = try String(contentsOf: repositoryRoot.appendingPathComponent(relative), encoding: .utf8)
        var result: [(number: Int, text: String)] = []
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { continue }
            result.append((number: index + 1, text: String(line)))
        }
        return result
    }
}
#endif
