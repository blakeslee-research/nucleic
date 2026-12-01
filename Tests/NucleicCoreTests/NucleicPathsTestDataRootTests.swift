import Foundation
import Testing

@testable import NucleicCore

// `NucleicPaths.testDataRoot` (DEBUG only) is the task-local seam that keeps the git runner's `host-git` folders, journal
// and index copies out of the real data root while tests run (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md).
// This suite deliberately carries no trait of its own: it must see `dataRoot` exactly as an untouched test does.
#if DEBUG
@Suite("NucleicPaths.testDataRoot: the task-local data-root seam")
struct NucleicPathsTestDataRootTests {
    private static func scratchRoot() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("nucleic-tests-dataroot-seam-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("testDataRootOverridesOnlyWithinItsTask")
    func testDataRootOverridesOnlyWithinItsTask() async {
        let outside = NucleicPaths.dataRoot
        let scoped = Self.scratchRoot()
        #expect(scoped.path != outside.path)

        // Started before the scope is entered, so it is a task that was never inside it.
        let concurrentOutside = Task.detached { NucleicPaths.dataRoot }

        let (here, inChild, inGroup, inDetached) = await NucleicPaths.$testDataRoot.withValue(scoped) {
            async let child = NucleicPaths.dataRoot
            let group = await withTaskGroup(of: URL.self) { group -> URL in
                group.addTask { NucleicPaths.dataRoot }
                return await group.next() ?? outside
            }
            // A detached task does not inherit task-locals: it is the "concurrent task outside the scope".
            let detached = await Task.detached { NucleicPaths.dataRoot }.value
            return (NucleicPaths.dataRoot, await child, group, detached)
        }

        #expect(here.path == scoped.path)
        #expect(inChild.path == scoped.path)
        #expect(inGroup.path == scoped.path)
        #expect(inDetached.path == outside.path)
        #expect(await concurrentOutside.value.path == outside.path)
        // Leaves nothing behind: the scope is gone and the unscoped answer is the one it was before.
        #expect(NucleicPaths.testDataRoot == nil)
        #expect(NucleicPaths.dataRoot.path == outside.path)
    }

    @Test("derivedPathsFollowTheOverride")
    func derivedPathsFollowTheOverride() {
        let scoped = Self.scratchRoot()
        NucleicPaths.$testDataRoot.withValue(scoped) {
            let root = scoped.path
            #expect(NucleicPaths.canonicalDataRoot.path == root)
            #expect(NucleicPaths.dataRootFormatMarkerURL.path
                == scoped.appendingPathComponent(DataRootFormatVersion.markerFileName).path)
            #expect(NucleicPaths.runDirectory.path == scoped.appendingPathComponent("run").path)
            #expect(NucleicPaths.secretsDirectory.path == scoped.appendingPathComponent("Secrets").path)
            // On macOS and Linux the logs sit directly in the root; on Windows they are under `logs`.
            #if os(Windows)
            #expect(NucleicPaths.logsDirectory.path == scoped.appendingPathComponent("logs").path)
            #else
            #expect(NucleicPaths.logsDirectory.path == root)
            #endif
        }
        // `projectsDirectory` and `storageLocations` are not asserted: with a set of resolved locations installed
        // by `NucleicPaths.install(_:)` (process-global, set by some other suites) they ignore `dataRoot` by design.
    }
}
#endif
