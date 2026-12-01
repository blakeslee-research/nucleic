import Foundation
import Testing

@testable import NucleicCore

// The tripwire for "no test writes under the real data root". `TestProcessGuards.install()` points the process at a
// temporary `NUCLEIC_DATA_DIR` (and `scripts/lib/run-tests.sh` does the same before `swift test` starts), so
// `NucleicPaths.dataRoot` must never be the installed app's own Application Support folder here.
// Deliberately no trait: a suite that carries `.hostGitTestTrust` would be looking at its own scoped folder instead.
@Suite("Test data root isolation")
struct TestDataRootIsolationTests {
    private static func resolved(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func isBeneath(_ url: URL, _ ancestor: URL) -> Bool {
        let path = resolved(url)
        let prefix = resolved(ancestor)
        return path == prefix || path.hasPrefix(prefix.hasSuffix("/") ? prefix : prefix + "/")
    }

    @Test("theTestProcessNeverUsesTheRealDataRoot")
    func theTestProcessNeverUsesTheRealDataRoot() {
        TestProcessGuards.install()
        let root = NucleicPaths.dataRoot

        // The real root is `<Application Support>/Nucleic`: the root itself, or anything under the user's
        // Application Support folder, is what a test must not touch.
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first
        if let appSupport {
            #expect(!Self.isBeneath(root, appSupport), "dataRoot \(root.path) is under Application Support")
            #expect(Self.resolved(root) != Self.resolved(appSupport.appendingPathComponent("Nucleic")))
        }

        // The environment is where the default comes from, so it must be set and be what `dataRoot` returns.
        let env = ProcessInfo.processInfo.environment[NucleicPaths.dataDirEnvKey] ?? ""
        #expect(!env.isEmpty)

        // A folder this guard (or the script) made lies under the system's temporary directory. A value the
        // caller chose on purpose is theirs to place, so it is only required to be off the real root.
        if TestProcessGuards.ownedDataRoot != nil {
            #expect(Self.isBeneath(root, FileManager.default.temporaryDirectory), "\(root.path) is not under a temp dir")
        }
    }

    #if DEBUG
    @Test("aScopedTestDataRootWinsOverTheProcessDefault")
    func aScopedTestDataRootWinsOverTheProcessDefault() {
        TestProcessGuards.install()
        let processDefault = NucleicPaths.dataRoot
        let scoped = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-tests-scoped-\(UUID().uuidString.prefix(8))", isDirectory: true)
        #expect(scoped.path != processDefault.path)

        NucleicPaths.$testDataRoot.withValue(scoped) {
            #expect(NucleicPaths.dataRoot.path == scoped.path)
        }
        // Outside the scope the process default is back, and it is the environment's folder.
        #expect(NucleicPaths.dataRoot.path == processDefault.path)
        #expect(NucleicPaths.testDataRoot == nil)
        let env = ProcessInfo.processInfo.environment[NucleicPaths.dataDirEnvKey] ?? ""
        #expect(processDefault.path == URL(fileURLWithPath: env, isDirectory: true).path)
    }
    #endif
}
