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

    /// Protects `GitTestRepo`'s `controlled: true` path (it takes `ProjectCloner.controlBase`, calls `install()` itself)
    /// and the spelling the code under test is handed.
    @Test("aControlledGitTestRepoIsCreatedBelowTheTemporaryBase", .hostGitTestTrust)
    func aControlledGitTestRepoIsCreatedBelowTheTemporaryBase() async throws {
        TestProcessGuards.install()
        let base = ProjectCloner.controlBase
        let repo = try await GitTestRepo(controlled: true)
        let container = repo.container
        defer { repo.cleanup() }

        #expect((container as NSString).deletingLastPathComponent == base)
        #expect(repo.root == (container as NSString).appendingPathComponent("repo"))
        #expect(Self.isBeneath(repo.root, base))
        for home in Self.homes {
            #expect(!Self.isBeneath(repo.root, (home as NSString).appendingPathComponent(".nucleic")))
        }
        // The fully resolved spelling, as the resolver requires of a repository below a root.
        #expect(Self.resolved(repo.root) == repo.root)
        #expect(FileManager.default.fileExists(atPath: (repo.root as NSString).appendingPathComponent(".git")))
        #expect(repo.project().isNucleicControlled)
        #expect(ProjectCloner.isControlledUncached(repo.root))

        repo.cleanup()
        #expect(!FileManager.default.fileExists(atPath: container))
        #expect(FileManager.default.fileExists(atPath: base), "cleanup removed the base itself")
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

    /// Protects `ControlBaseCache.testRedirectedBase` (task-local first, process default second) and that a binding
    /// leaves the cache and the process default alone.
    @Test("aTaskLocalControlBaseWinsOverTheProcessDefaultAndIsRestored")
    func aTaskLocalControlBaseWinsOverTheProcessDefaultAndIsRestored() async {
        TestProcessGuards.install()
        let processDefault = ProjectCloner.controlBase
        let cached = ProjectCloner.ControlBaseCache.shared.base
        let scoped = (FileManager.default.temporaryDirectory.path as NSString)
            .appendingPathComponent("nucleic-tests-scoped-cb-\(UUID().uuidString.prefix(8))")
        #expect(scoped != processDefault)

        // Started before the scope: a task that was never inside it.
        let outside = Task.detached { ProjectCloner.controlBase }

        let (here, child, detached, controlled) = await ProjectCloner.ControlBaseCache.$testControlBase.withValue(scoped) {
            async let inChild = ProjectCloner.controlBase
            let inDetached = await Task.detached { ProjectCloner.controlBase }.value
            return (ProjectCloner.controlBase, await inChild, inDetached, ProjectCloner.isControlled(scoped + "/repo"))
        }
        #expect(here == scoped)
        #expect(child == scoped)
        #expect(controlled)
        // A detached task inherits no task-local: it sees the process default.
        #expect(detached == processDefault)
        #expect(await outside.value == processDefault)

        // Restored: the process default again, nothing bound, the cache and the default untouched.
        #expect(ProjectCloner.ControlBaseCache.testControlBase == nil)
        #expect(ProjectCloner.controlBase == processDefault)
        #expect(ProjectCloner.ControlBaseCache.testProcessDefault == processDefault)
        #expect(ProjectCloner.ControlBaseCache.shared.base == cached)
        #expect(!ProjectCloner.isControlled(scoped + "/repo"))

        // Nested scopes shadow each other and unwind in order.
        ProjectCloner.ControlBaseCache.$testControlBase.withValue(scoped) {
            ProjectCloner.ControlBaseCache.$testControlBase.withValue(scoped + "-inner") {
                #expect(ProjectCloner.controlBase == scoped + "-inner")
            }
            #expect(ProjectCloner.controlBase == scoped)
        }
        #expect(ProjectCloner.controlBase == processDefault)
    }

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

    /// Protects the release build: every name of the seam, in `ProjectCloner.swift`, sits inside an `#if DEBUG`
    /// region, and the release derivation `ControlBaseCache.shared.base` is still there outside of one, read in one place.
    @Test("theControlBaseSeamIsInsideIfDebug")
    func theControlBaseSeamIsInsideIfDebug() throws {
        let lines = try Self.code(of: "Sources/NucleicCore/Git/ProjectCloner.swift")
        let seamNames = ["testControlBase", "testProcessDefault", "testRedirectedBase", "processDefaultBase", "processDefaultLock"]

        // A stack of "this region is compiled only when DEBUG is"; `#else` and `#elseif` end that for their branch.
        var stack: [Bool] = []
        var seen = 0
        var releaseReads: [Int] = []
        for (number, text) in lines {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#if") {
                stack.append(trimmed == "#if DEBUG")
            } else if trimmed.hasPrefix("#else") || trimmed.hasPrefix("#elseif") {
                if !stack.isEmpty { stack[stack.count - 1] = false }
            } else if trimmed.hasPrefix("#endif") {
                if !stack.isEmpty { stack.removeLast() }
            }
            if seamNames.contains(where: { text.contains($0) }) {
                seen += 1
                #expect(stack.contains(true), "ProjectCloner.swift:\(number) names the control-base test seam outside #if DEBUG: \(trimmed)")
            }
            if text.contains("ControlBaseCache.shared") {
                #expect(!stack.contains(true), "ProjectCloner.swift:\(number): the release derivation is inside #if DEBUG: \(trimmed)")
                releaseReads.append(number)
            }
        }
        #expect(stack.isEmpty, "unbalanced #if in ProjectCloner.swift")
        #expect(seen >= 5, "the pin found only \(seen) seam lines: it no longer looks at the seam")
        // `controlBase`'s release path is the one read of the shared cache (the seam is in front of it, not instead of it).
        #expect(releaseReads.count == 1, "ControlBaseCache.shared is read at \(releaseReads) in ProjectCloner.swift")
    }

    /// Protects the redirect from being bypassed: nothing under `Sources/` or `hydrangea/Sources/` outside `ProjectCloner.swift`
    /// names `ControlBaseCache` (a direct reader would still see the real base in a test process), and none derives the
    /// control base on its own with `appendingPathComponent("control")` (the one derivation is the cache's).
    @Test("noOneReadsTheControlBaseCacheOrDerivesTheBaseOutsideProjectCloner")
    func noOneReadsTheControlBaseCacheOrDerivesTheBaseOutsideProjectCloner() throws {
        let fm = FileManager.default
        var scanned = 0
        var violations: [String] = []
        // `hydrangea/Sources` (the SDK) is scanned for the cache only: its key custody has an unrelated `control` folder.
        for (directory, scansDerivation) in [("Sources", true), ("hydrangea/Sources", false)] {
            let top = Self.repositoryRoot.appendingPathComponent(directory)
            guard let walker = fm.enumerator(at: top, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                if url.path.hasSuffix("Sources/NucleicCore/Git/ProjectCloner.swift") { continue }
                let relative = String(url.path.dropFirst(Self.repositoryRoot.path.count + 1))
                let text = try String(contentsOf: url, encoding: .utf8)
                scanned += 1
                for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                    guard !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") else { continue }
                    if line.contains("ControlBaseCache") {
                        violations.append("\(relative):\(index + 1) reads ControlBaseCache directly; use ProjectCloner.controlBase")
                    }
                    if scansDerivation, line.contains("appendingPathComponent(\"control\"") {
                        violations.append("\(relative):\(index + 1) derives a control folder on its own; use ProjectCloner.controlBase")
                    }
                }
            }
        }
        #expect(violations.isEmpty, "\(violations.joined(separator: "\n"))")
        #expect(scanned > 100, "the pin scanned only \(scanned) files: the source tree moved")
    }
}
#endif
