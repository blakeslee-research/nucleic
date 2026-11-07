import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaCore
@testable import HydrangeaMesh
@testable import HydrangeaNode
@testable import NucleicCore

/// Canary 1032: `durability-install` at +6 s, `node-start` at +29 s on the Mac with the most data.
/// The mesh must not wait on the durability pass (the producer's first tick) or on the presence
/// publications the project-key startup pass used to make ahead of `node.start()`, and the launch
/// must say where its time went.
@MainActor
@Suite(
    "AppStore start order", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct AppStoreStartOrderTests {
    @Test func theNodeIsRunningWhileTheFirstDurabilityPassIsStillBlocked() async throws {
        let tickGate = AppNodeSuspensionGate()
        let head = HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: UUID(), stream: .history),
            manifestID: "start-order-manifest", ownerGeneration: 1, snapshotSeq: 2)
        let runtime = AppHydrangeaNodeRuntime(
            durabilityTickGate: tickGate,
            durabilityEmittedHead: head,
            lanSucceeds: true)
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer()
        let durability = try #require(runtime.durability())

        // Drive the producer's first tick into its gate: it is entered and stays there.
        await runtime.clock.waitUntilSleeping(2)
        await runtime.clock.releaseOne(duration: .seconds(10))
        await durability.tickEntered.waitUntilCount()

        // `startSyncServer` returned, the mesh reports running, and the pass is inside its gate:
        // entered (`ticks`), not completed (its head callback comes after the gate).
        #expect(fixture.store.syncRunning)
        #expect(await tickGate.arrivalCount() == 1)
        #expect(durability.snapshot().ticks == 1)
        #expect(durability.snapshot().headCallbacks == 0)

        await tickGate.release()
        #expect(await hydrangeaEventually {
            await MainActor.run { durability.snapshot().headCallbacks == 1 }
        })
        await fixture.store.stopSyncServer()
    }

    @Test func startSyncServerLogsOnePhaseLineInOrderWithTimeSinceLaunch() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        runtime.installOverride()
        let lines = MeshLifecycleLines()
        AppStore.meshLifecycleLogSink = { _, message in lines.append(message) }
        defer {
            AppStore.meshLifecycleLogSink = nil
            AppStore.hydrangeaNodeServerDependenciesOverride = nil
        }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer()

        // The sink is process-wide, so another store's start may land a line too; this store's
        // reached the seam path and ran every phase.
        let phaseLines = lines.all.filter {
            $0.hasPrefix("startSyncServer phases:") && $0.contains("settle=")
        }
        let line = try #require(phaseLines.first)
        // Names appear in the order they ran, each with a duration in whole milliseconds.
        let names = ["prepare", "install", "quarantine", "nodeStart", "followUp", "settle"]
        var searchFrom = line.startIndex
        for name in names {
            let range = try #require(
                line.range(of: "\(name)=", range: searchFrom..<line.endIndex),
                "\(name) missing or out of order in: \(line)")
            searchFrom = range.upperBound
        }
        // One " ms" per phase, and one for sinceLaunch.
        #expect(line.components(separatedBy: " ms").count - 1 == names.count + 1)
        #expect(line.contains("sinceLaunch="))
        await fixture.store.stopSyncServer()
    }

    @Test func theStartupQuarantinePassDefersItsPresenceToTheCaller() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let gate = AppStore.StartupPresenceGate()
        #expect(!gate.changed)
        // With a gate the pass publishes nothing itself: it notes that presence changed so the
        // caller publishes once, after `node.start()`. Without one it publishes as before.
        await fixture.store.retryProjectKeyQuarantineAtStartup(presence: gate)
        #expect(gate.changed)
    }
}

private final class MeshLifecycleLines: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ line: String) { lock.withLock { storage.append(line) } }
    var all: [String] { lock.withLock { storage } }
}
