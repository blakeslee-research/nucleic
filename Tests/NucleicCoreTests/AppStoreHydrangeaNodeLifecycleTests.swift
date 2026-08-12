import Foundation
import Testing
import NucleicProtocol

@testable import NucleicCore

@MainActor
@Suite("AppStore HydrangeaNode lifecycle", .serialized, .isolatedContainerSettings)
struct AppStoreHydrangeaNodeLifecycleTests {
    @Test func legacyRoutesThroughIntactServerBodyAndStopOrder() async throws {
        let identity = DeviceIdentity()
        AppStore.hydrangeaLegacyIdentityLoaderOverride = { identity }
        defer {
            AppStore.hydrangeaLegacyIdentityLoaderOverride = nil
        }

        let fixture = try await AppStoreHydrangeaFixture(rollout: .legacy)
        defer { fixture.cleanup() }
        let listener = AppLifecycleListener(blockOnStop: true)

        await fixture.store.startSyncServer(additionalListeners: [listener])

        #expect(fixture.store.hydrangeaNode == nil)
        #expect(fixture.store.syncHostID == identity.hostID)
        #expect(fixture.store.syncRunning)
        #expect(listener.snapshot().startCalls == 1)
        #expect(listener.snapshot().isLive)

        let stop = Task { await fixture.store.stopSyncServer() }
        let stopReached = await hydrangeaEventually {
            listener.snapshot().stopEntered
        }
        #expect(stopReached)
        // The intact legacy body clears its published state only after SyncHost/listener teardown.
        #expect(fixture.store.syncRunning)
        #expect(fixture.store.syncHost != nil)

        listener.releaseStop()
        await stop.value

        #expect(listener.snapshot().stopCalls == 1)
        #expect(!fixture.store.syncRunning)
        #expect(fixture.store.syncHost == nil)
        #expect(fixture.store.syncActiveTransports.isEmpty)
        #expect(fixture.store.syncTransportHealth.isEmpty)
    }

    @Test func serverRoutesThroughOneNodeAndFoldsLifecycleDiagnostics() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            runtime.replaceDependencies(appStore: store, live: live)
        }
        defer {
            AppStore.hydrangeaNodeServerDependenciesOverride = nil
        }

        let fixture = try await AppStoreHydrangeaFixture(rollout: .server)
        defer { fixture.cleanup() }
        let supplemental = AppLifecycleListener()

        await fixture.store.startSyncServer(additionalListeners: [supplemental])
        let firstNode = try #require(fixture.store.hydrangeaNode)
        await fixture.store.startSyncServer(additionalListeners: [supplemental])
        let secondNode = try #require(fixture.store.hydrangeaNode)

        let running = runtime.snapshot()
        let commits = runtime.commitSnapshots()
        #expect(firstNode === secondNode)
        #expect(running.identityLoads == 1)
        #expect(running.storeCreations == 1)
        #expect(running.hostCreations == 1)
        #expect(running.hostStarts == 1)
        #expect(commits == [AppStoreMigrationHookProbe.LeaseSnapshot(
            generationID: 1,
            identityHostID: runtime.identity.hostID,
            hostMatches: true,
            storeMatches: true)])
        #expect(running.events.prefix(3) == [
            "host.start",
            "migration.didCommit",
            "migration.didCommit.forwarded",
        ])

        // LAN failed, but the supplemental listener kept the node viable; the node snapshot was
        // folded into the legacy AppStore observables consumed by Settings and headless hosts.
        #expect(fixture.store.syncRunning)
        #expect(fixture.store.syncActiveTransports.isEmpty)
        #expect(fixture.store.syncTransportHealth[.lan] == "LAN: port unavailable")
        #expect(fixture.store.syncHostID == runtime.identity.hostID)
        #expect(fixture.store.syncHost != nil)
        #expect(fixture.store.syncPairedStore != nil)
        #expect(fixture.store.hydrangeaService.coordinator != nil)
        #expect(runtime.lanListener.snapshot().startCalls == 1)
        #expect(supplemental.snapshot().startCalls == 1)

        await fixture.store.stopSyncServer()

        let stopped = runtime.snapshot()
        #expect(runtime.recordedStopCalls() == [1])
        #expect(stopped.hostStops == 1)
        #expect(stopped.clientSliceWasStoppedBeforeHost == true)
        let willStop = stopped.events.firstIndex(of: "migration.willStop")
        let clientStopped = stopped.events.firstIndex(of: "migration.clientSliceStopped")
        let hostStopped = stopped.events.firstIndex(of: "host.stop")
        #expect(willStop != nil && clientStopped != nil && hostStopped != nil)
        if let willStop, let clientStopped, let hostStopped {
            #expect(willStop < clientStopped)
            #expect(clientStopped < hostStopped)
        }
        #expect(!fixture.store.syncRunning)
        #expect(fixture.store.syncHost == nil)
        #expect(fixture.store.syncPairedStore == nil)
        #expect(fixture.store.syncActiveTransports.isEmpty)
        #expect(fixture.store.syncTransportHealth.isEmpty)
        #expect(fixture.store.hydrangeaService.coordinator == nil)
        #expect(supplemental.snapshot().stopCalls == 1)
    }

    @Test func serverPairingWrappersUseNodeWindowAndRequestIDs() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            runtime.replaceDependencies(appStore: store, live: live)
        }
        defer {
            AppStore.hydrangeaNodeServerDependenciesOverride = nil
        }

        let fixture = try await AppStoreHydrangeaFixture(rollout: .server)
        defer { fixture.cleanup() }
        let supplemental = AppLifecycleListener()
        await fixture.store.startSyncServer(additionalListeners: [supplemental])

        await fixture.store.beginPairing()
        let node = try #require(fixture.store.hydrangeaNode)
        let diagnostics = await node.diagnostics.serverSnapshot()
        let window = try #require(diagnostics.pairingWindow)
        #expect(fixture.store.pairingQR == window.qrString)
        #expect(fixture.store.hydrangeaNodePairingWindowID == window.id)

        let firstResponse = Task {
            await runtime.requestInboundPairing(deviceID: "mac-old", label: "Old Mac")
        }
        #expect(await hydrangeaEventually {
            await MainActor.run {
                fixture.store.pendingMacPairRequest?.deviceID == "mac-old"
            }
        })
        await fixture.store.respondToMacPairing(deviceID: "mac-old", approve: true)
        #expect(await firstResponse.value)
        #expect(fixture.store.pendingMacPairRequest == nil)

        let currentResponse = Task {
            await runtime.requestInboundPairing(deviceID: "mac-current", label: "Current Mac")
        }
        #expect(await hydrangeaEventually {
            await MainActor.run {
                fixture.store.pendingMacPairRequest?.deviceID == "mac-current"
            }
        })

        // The old device response cannot resolve a newer request, even though the window remains.
        await fixture.store.respondToMacPairing(deviceID: "mac-old", approve: false)
        #expect(fixture.store.pendingMacPairRequest?.deviceID == "mac-current")
        #expect(fixture.store.hydrangeaInboundPairingRequestID != nil)

        await fixture.store.respondToMacPairing(deviceID: "mac-current", approve: false)
        #expect(await currentResponse.value == false)
        #expect(fixture.store.pendingMacPairRequest == nil)
        #expect(fixture.store.hydrangeaInboundPairingRequestID == nil)

        await fixture.store.stopSyncServer()
    }
}
