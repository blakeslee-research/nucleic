import Foundation
import HydrangeaCore
import Testing

@testable import NucleicCore

/// The app's git runner and the Hydrangea SDK's spawn on one serial queue, so the pipe-create →
/// fork/exec serialization that closes the fd-inheritance race stays process-wide now that SDK
/// code runs its own `HydrangeaCore.GitRunner` in the same process.
@Suite struct GitRunnerSpawnQueueTests {
    @Test func appAndSDKRunnersShareOneSpawnQueue() {
        #expect(NucleicCore.GitRunner.spawnQueue === HydrangeaCore.GitRunner.spawnQueue)
    }
}
