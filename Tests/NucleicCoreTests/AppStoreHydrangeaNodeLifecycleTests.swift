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
        #expect(fixture.store.compatibilityHydrangeaService.coordinator != nil)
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
        #expect(fixture.store.compatibilityHydrangeaService.coordinator == nil)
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

    // MARK: - Checkpoint 2b selector matrix
    //
    // `.legacy` and `.server` are pinned above (and by the first case in this section): the node
    // client must not exist and the *compatibility hook* must keep starting the app-owned
    // `PeerClient`. Everything below asserts that `.client` moves exactly that ownership — and
    // nothing else — to the node.

    /// `.server` regression pin: the app still owns the client, the node builds none of the
    /// node-owned client machinery, and teardown still runs the deprecated compatibility slice.
    @Test func serverKeepsTheLegacyAppOwnedClientAndBuildsNoNodeClient() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            runtime.replaceDependencies(appStore: store, live: live)
        }
        defer {
            AppStore.hydrangeaNodeServerDependenciesOverride = nil
        }

        let fixture = try await AppStoreHydrangeaFixture(rollout: .server)
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])

        #expect(fixture.store.hydrangeaNodeClientOwnership == .compatibilityHook)
        // The app-owned `PeerClient` is private, so the pin goes through a Mirror lookup that
        // reports `found` separately — a rename or storage change fails loudly instead of
        // silently reading as "nil, so the node must own it".
        let legacyClient = hydrangeaStoredProperty(fixture.store, "peerClient")
        #expect(legacyClient.found)
        #expect(!legacyClient.isNil)
        #expect(runtime.sampleAtServerCommit()?.legacyPeerClient == true)
        #expect(runtime.snapshot().events.contains("app.legacyClientStarted"))

        // …and none of the node-owned client slice was built.
        #expect(runtime.clientRuntimeCount() == 0)
        #expect(runtime.discoveryCount() == 0)
        #expect(runtime.pathMonitorCount() == 0)
        #expect(runtime.clientCommitGenerations().isEmpty)
        #expect(runtime.sampleAtClientCommit() == nil)
        #expect(fixture.store.hydrangeaNodeClientLease == nil)

        await fixture.store.stopSyncServer()

        #expect(runtime.recordedStopOwnerships() == [.compatibilityHook])
        #expect(runtime.recordedStopCalls() == [1])
        let events = runtime.snapshot().events
        #expect(events.contains("migration.clientSliceStopped"))
        #expect(!events.contains("migration.appDependentSliceStopped"))
    }

    @Test func serverLeaveMeshPurgesRemoteArtifactsWhileMeshIsStopped() async throws {
        let fixture = try await AppStoreHydrangeaFixture(rollout: .server)
        defer { fixture.cleanup() }
        let deviceID = "mesh-off-mac"
        let sessionID = try await fixture.seedRemoteArtifacts(deviceID: deviceID)
        fixture.store.pairedDevices = [macDevice(deviceID, label: "Offline Mac", pairedAt: 1)]

        #expect(await fixture.hasMirror(sessionID: sessionID))
        #expect(try await fixture.hasCasts(deviceID: deviceID))
        await fixture.store.leaveMesh()
        #expect(await !fixture.hasMirror(sessionID: sessionID))
        #expect(try await !fixture.hasCasts(deviceID: deviceID))
    }

    @Test func serverLeaveMeshTombstonesAndPurgesWhileMeshIsRunning() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            runtime.replaceDependencies(appStore: store, live: live)
        }
        defer {
            AppStore.hydrangeaNodeServerDependenciesOverride = nil
        }

        let fixture = try await AppStoreHydrangeaFixture(rollout: .server)
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        let deviceID = "mesh-on-mac"
        let device = macDevice(deviceID, label: "Online Mac", pairedAt: 1)
        await runtime.pairedStore.upsert(device)
        fixture.store.pairedDevices = [device]
        let sessionID = try await fixture.seedRemoteArtifacts(deviceID: deviceID)

        await fixture.store.leaveMesh()

        #expect(await runtime.pairedStore.isTombstoned(deviceID))
        #expect(await !fixture.hasMirror(sessionID: sessionID))
        #expect(try await !fixture.hasCasts(deviceID: deviceID))
        #expect(await hydrangeaEventually {
            await MainActor.run { fixture.store.pairedDevices.isEmpty }
        })
        await fixture.store.stopSyncServer()
    }

    /// `.client`: the server commit folds without starting an app-owned client, and the node's own
    /// client commit is what installs the app bindings. Stop then unwinds app-dependent slice →
    /// node client → host, in that order.
    @Test func clientCommitsTheNodeOwnedSliceWithoutAnAppOwnedPeerClient() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            runtime.replaceDependencies(appStore: store, live: live)
        }
        defer {
            AppStore.hydrangeaNodeServerDependenciesOverride = nil
        }

        let fixture = try await AppStoreHydrangeaFixture(rollout: .client)
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer()
        let node = try #require(fixture.store.hydrangeaNode)

        #expect(fixture.store.hydrangeaNodeClientOwnership == .nodeOwned)
        #expect(runtime.commitSnapshots().map(\.generationID) == [1])
        // Gate: `nodeServerDidCommit` still folds the server, but starts no app client.
        #expect(runtime.sampleAtServerCommit()?.legacyPeerClient == false)
        let legacyClient = hydrangeaStoredProperty(fixture.store, "peerClient")
        #expect(legacyClient.found)
        #expect(legacyClient.isNil)
        #expect(!runtime.snapshot().events.contains("app.legacyClientStarted"))

        // The node committed its own client, and *that* is what installed the app bindings.
        #expect(runtime.clientCommitGenerations() == [1])
        #expect(runtime.sampleAtClientCommit()?.sliceLive == true)
        #expect(runtime.snapshot().events.contains("app.nodeClientBindingsInstalled"))
        #expect(fixture.store.hydrangeaNodeClientLease != nil)
        #expect(fixture.store.transcriptSyncCoordinator != nil)
        #expect(fixture.store.transcriptSyncTicker != nil)
        #expect(fixture.store.compatibilityHydrangeaService.coordinator != nil)
        let appProducer = hydrangeaStoredProperty(fixture.store, "hydrangeaTicker")
        #expect(appProducer.found)
        #expect(!appProducer.isNil)
        #expect(fixture.store.hydrangeaOwnerDeviceIDProvider.value() == runtime.identity.hostID)

        let client = try #require(runtime.clientRuntime())
        let started = client.snapshot()
        #expect(runtime.clientRuntimeCount() == 1)
        #expect(started.startCalls == 1)
        // Every handler is installed *before* the runtime starts, so no inbound frame can race
        // an unhandled channel.
        #expect(started.handlersAtStart == Set(AppNodeClientHandler.allCases))
        #expect(started.headObserverInstalls == 1)
        // The direct headless start bound the fake LAN listener, so discovery and the
        // unconditional path monitor both belong to the node generation.
        #expect(runtime.discoveryCount() == 1)
        #expect(started.discoveryWasProvided == true)
        #expect(runtime.pathMonitorCount() == 1)
        #expect(runtime.pathMonitor()?.counts().starts == 1)

        // The now-default checkpoint cannot fall back to the permanently-nil app `peerClient`:
        // the lock request reaches the node lease and returns the fake runtime's answer.
        client.stageLockOutcome(.granted)
        let lockOutcome = await fixture.store.hydrangeaNodeClientLease?.hydrangeaLockAcquire(
            projectUUID: UUID(), domainRef: "main", sessionID: "lease-lock",
            paths: ["Sources"], from: "authority")
        #expect(lockOutcome == .granted)
        #expect(client.snapshot().lockAcquireCalls == 1)

        let startEvents = runtime.snapshot().events
        let serverForwarded = startEvents.firstIndex(of: "migration.didCommit.forwarded")
        let clientStarted = startEvents.firstIndex(of: "client.start")
        let clientCommitted = startEvents.firstIndex(of: "migration.clientDidCommit")
        #expect(serverForwarded != nil && clientStarted != nil && clientCommitted != nil)
        if let serverForwarded, let clientStarted, let clientCommitted {
            #expect(serverForwarded < clientStarted)
            #expect(clientStarted < clientCommitted)
        }

        await fixture.store.stopSyncServer()

        // The node-owned generation stop drives the *app-dependent* slice, never the deprecated
        // compatibility one.
        #expect(runtime.recordedStopOwnerships() == [.nodeOwned])
        #expect(runtime.recordedStopCalls() == [1])
        let stopEvents = runtime.snapshot().events
        #expect(!stopEvents.contains("migration.clientSliceStopped"))
        let willStop = stopEvents.firstIndex(of: "migration.generationWillStop")
        let appDependent = stopEvents.firstIndex(of: "migration.appDependentSliceStopped")
        let clientStopped = stopEvents.lastIndex(of: "client.stop")
        let hostStopped = stopEvents.firstIndex(of: "host.stop")
        #expect(willStop != nil && appDependent != nil && clientStopped != nil && hostStopped != nil)
        if let willStop, let appDependent, let clientStopped, let hostStopped {
            #expect(willStop < appDependent)
            #expect(appDependent < clientStopped)  // app-dependent < node client
            #expect(clientStopped < hostStopped)  // node client < host
        }
        #expect(runtime.snapshot().clientSliceWasStoppedBeforeHost == true)
        #expect(client.snapshot().stopCalls == 1)
        #expect(runtime.pathMonitor()?.counts().stops == 1)
        #expect(fixture.store.hydrangeaNodeClientLease == nil)
        #expect(fixture.store.transcriptSyncCoordinator == nil)
        #expect(fixture.store.compatibilityHydrangeaService.coordinator == nil)
        #expect(!fixture.store.syncRunning)
        #expect(fixture.store.syncHost == nil)

        // Capability + open is pinned to one committed generation. If restart retires that
        // generation while open is suspended, the stale sink is closed on the old runtime and
        // neither its result nor later cleanup can touch the replacement generation.
        await fixture.store.startSyncServer()
        let oldClient = try #require(runtime.clientRuntime(generation: 2))
        let oldLease = try #require(fixture.store.hydrangeaNodeClientLease)
        let openGate = AppNodeSuspensionGate()
        oldClient.stageTransfer(channel: AppNodeTransferChannel(), openGate: openGate)
        let staleOpen = Task {
            await oldLease.openTransferChannelIfCapable(to: "transfer-peer")
        }
        await openGate.waitUntilReached()
        await node.restartTransports(TransportSelection(
            enabled: [.lan], directPathEnabled: true))
        #expect(await hydrangeaEventually { runtime.clientRuntimeCount() == 3 })
        let newClient = try #require(runtime.clientRuntime(generation: 3))
        let newChannel = AppNodeTransferChannel()
        newClient.stageTransfer(channel: newChannel)
        await openGate.release()
        #expect(await staleOpen.value == nil)
        #expect(oldClient.snapshot().transferCloseCalls == 1)
        #expect(newClient.snapshot().transferCloseCalls == 0)

        let newLease = try #require(fixture.store.hydrangeaNodeClientLease)
        #expect(await newLease.openTransferChannelIfCapable(to: "transfer-peer") != nil)
        await oldLease.closeTransferChannel(to: "transfer-peer")
        #expect(newClient.snapshot().transferCloseCalls == 0)
        await newLease.closeTransferChannel(to: "transfer-peer")
        #expect(newClient.snapshot().transferCloseCalls == 1)
        await fixture.store.stopSyncServer()
    }

    /// Gate A, app-level variant: `meshPeers` is fed by the node's peer snapshots, and a late
    /// emission from a *retired* generation can never repopulate it.
    @Test func clientFoldsNodePeerSnapshotsAndIgnoresRetiredGenerations() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            runtime.replaceDependencies(appStore: store, live: live)
        }
        defer {
            AppStore.hydrangeaNodeServerDependenciesOverride = nil
        }

        let fixture = try await AppStoreHydrangeaFixture(rollout: .client)
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])

        let first = try #require(runtime.clientRuntime(generation: 1))
        // Keep the stream open past `stop()` so the ghost emission below is actually *delivered*
        // and has to be rejected on generation, rather than swallowed by a finished stream.
        first.keepPresenceStreamOpenOnStop()
        first.emitPresence([peerPresence("peer-a", label: "Peer A")])
        #expect(await hydrangeaEventually {
            await MainActor.run { fixture.store.meshPeers.map(\.deviceID) == ["peer-a"] }
        })

        await fixture.store.stopSyncServer()
        // The node publishes an empty closing snapshot; the app-dependent stop deliberately
        // leaves `meshPeers` to that snapshot rather than clearing it itself.
        #expect(await hydrangeaEventually {
            await MainActor.run { fixture.store.meshPeers.isEmpty }
        })

        first.emitPresence([peerPresence("ghost", label: "Ghost")])
        try? await Task.sleep(for: .milliseconds(200))
        #expect(fixture.store.meshPeers.isEmpty)

        // A restart is a new generation: its snapshots fold, and the retired generation's still
        // don't.
        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        #expect(runtime.clientRuntimeCount() == 2)
        let second = try #require(runtime.clientRuntime(generation: 2))
        second.emitPresence([peerPresence("peer-b", label: "Peer B")])
        #expect(await hydrangeaEventually {
            await MainActor.run { fixture.store.meshPeers.map(\.deviceID) == ["peer-b"] }
        })

        first.emitPresence([peerPresence("ghost", label: "Ghost")])
        try? await Task.sleep(for: .milliseconds(200))
        #expect(fixture.store.meshPeers.map(\.deviceID) == ["peer-b"])

        await fixture.store.stopSyncServer()
    }

    /// `.client`: `joinMesh` / `revokeDevice` / `leaveMesh` all route through the node's client —
    /// including `leaveMesh`, which checkpoint 2b switched off the app's direct `syncHost` path.
    @Test func clientRoutesMembershipWrappersThroughTheNode() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            runtime.replaceDependencies(appStore: store, live: live)
        }
        defer {
            AppStore.hydrangeaNodeServerDependenciesOverride = nil
        }

        let fixture = try await AppStoreHydrangeaFixture(rollout: .client)
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer()
        let client = try #require(runtime.clientRuntime())

        client.stagePairing(macDevice("mac-a", label: "Mac A", pairedAt: 1))
        try await fixture.store.joinMesh(with: "nucleic://pair/a")
        client.stagePairing(macDevice("mac-b", label: "Mac B", pairedAt: 2))
        try await fixture.store.joinMesh(with: "nucleic://pair/b")

        var snapshot = client.snapshot()
        #expect(snapshot.pairAttempts == 2)
        // The node republishes its own dialable addresses before each pairing hello — the app no
        // longer reaches around it to do that.
        #expect(snapshot.localAddressUpdates >= 2)
        #expect(snapshot.reconcileCalls == 2)
        #expect(snapshot.rosterPushes >= 2)
        #expect(hydrangeaStoredProperty(fixture.store, "peerClient").isNil)
        #expect(await hydrangeaEventually {
            await MainActor.run {
                fixture.store.pairedDevices.map(\.deviceID).sorted() == ["mac-a", "mac-b"]
            }
        })
        // Pairing republished the node's presence view, so the app's peer table came from the
        // node rather than from an app-owned client.
        #expect(await hydrangeaEventually {
            await MainActor.run {
                fixture.store.meshPeers.map(\.deviceID).sorted() == ["mac-a", "mac-b"]
            }
        })

        await fixture.store.revokeDevice("mac-a")
        snapshot = client.snapshot()
        #expect(snapshot.reconcileCalls > 2)
        #expect(await hydrangeaEventually {
            await MainActor.run { fixture.store.pairedDevices.map(\.deviceID) == ["mac-b"] }
        })

        let sessionID = try await fixture.seedRemoteArtifacts(deviceID: "mac-b")
        #expect(await fixture.hasMirror(sessionID: sessionID))
        #expect(try await fixture.hasCasts(deviceID: "mac-b"))
        let reconcilesBeforeLeave = snapshot.reconcileCalls
        await fixture.store.leaveMesh()
        #expect(client.snapshot().reconcileCalls > reconcilesBeforeLeave)
        #expect(await runtime.pairedStore.isTombstoned("mac-b"))
        #expect(await !fixture.hasMirror(sessionID: sessionID))
        #expect(try await !fixture.hasCasts(deviceID: "mac-b"))
        #expect(await hydrangeaEventually {
            await MainActor.run { fixture.store.pairedDevices.isEmpty }
        })

        // Identity reset drains compatibility production, invalidates the shared provider, and
        // installs the replacement before reopening the same process-lifetime service.
        #expect(fixture.store.hydrangeaOwnerDeviceIDProvider.value() == runtime.identity.hostID)
        await fixture.store.resetHydrangeaMeshConfig()
        #expect(fixture.store.hydrangeaOwnerDeviceIDProvider.value()
            == runtime.replacementIdentity.hostID)

        await fixture.store.stopSyncServer()
    }

    /// `.client`: a mesh dispatch is sent by the *node's* client runtime, and the app installs no
    /// correlation waiter of its own at any point along the way.
    @Test func clientRoutesDispatchThroughTheNodeAndKeepsNoAppWaiters() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            runtime.replaceDependencies(appStore: store, live: live)
        }
        defer {
            AppStore.hydrangeaNodeServerDependenciesOverride = nil
        }

        let fixture = try await AppStoreHydrangeaFixture(rollout: .client)
        defer { fixture.cleanup() }
        // A cloneable origin makes the peer an eligible *cloner*, so one dispatch exercises both
        // node-routed request kinds: `createProject`, then `startChat` into the cloned project.
        try await fixture.repo.addBareRemote()
        let project = try #require(await fixture.store.addProject(
            name: "demo", rootPath: fixture.repo.root, defaultBranch: "main"))
        // Pin the descriptor so the scorer runs off a cached repo identity rather than a git probe.
        fixture.store.projectDescriptorCache[project.id] = ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: "root-commit",
            normalizedRemote: nil, defaultBranch: "main")

        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        let client = try #require(runtime.clientRuntime())

        let peerID = "peer-runner"
        fixture.store.runnerPresenceByHost[peerID] = RunnerPresence(
            hostName: "Runner", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, backends: [], projects: [], canCreateProjects: true,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        // Liveness reaches the app only through the node's presence fold — the same path the
        // gate-A case pins.
        client.emitPresence([peerPresence(peerID, label: "Runner")])
        #expect(await hydrangeaEventually {
            await MainActor.run { fixture.store.meshPeers.contains { $0.deviceID == peerID } }
        })

        let clonedProject = ProjectID.generate()
        let landedSession = SessionID(rawValue: "session-dispatched")
        client.autoAnswerProjectCreated { requestID in
            WireProjectCreated(requestID: requestID, projectID: clonedProject, name: "demo")
        }
        client.autoAnswerChat { requestID in
            WireChatStarted(requestID: requestID, sessionID: landedSession)
        }

        let landing = await fixture.store.dispatchChatToMesh(project: project, message: "hello")
        #expect(landing?.hostID == peerID)
        #expect(landing?.sessionID == landedSession)

        let sent = client.snapshot().sentCommands
        #expect(sent.map(sentCommandLabel) == ["project", "chat", "listSessions", "listDashboard"])
        #expect(sent.allSatisfy { $0.deviceID == peerID })
        // The correlation waiter lives in the node: the app's maps were empty at every send, and
        // stay empty after the round trip.
        #expect(sent.allSatisfy { $0.chatWaitersAtSend == 0 && $0.projectWaitersAtSend == 0 })
        #expect(fixture.store.chatStartedWaiters.isEmpty)
        #expect(fixture.store.projectCreatedWaiters.isEmpty)
        // Each correlated request carried its own id — the chat is not a replay of the clone.
        let correlated = sent.compactMap(requestID(of:))
        #expect(correlated.count == 2)
        #expect(Set(correlated).count == 2)

        await fixture.store.stopSyncServer()
    }

    // MARK: - Checkpoint 2c selector matrix

    @Test func clientRouteHostsTransferInCompatibilityEngineOnly() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            runtime.replaceDependencies(appStore: store, live: live)
        }
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture(rollout: .client)
        defer { fixture.cleanup() }
        let project = try #require(await fixture.store.addProject(
            name: "compat-transfer-project", rootPath: fixture.repo.root, defaultBranch: "main"))
        let movingSession = try await fixture.store.createSession(
            in: project, title: "compat-moving", prompt: "")
        await fixture.store.startSyncServer()

        let node = try #require(fixture.store.hydrangeaNode)
        let client = try #require(runtime.clientRuntime())
        let sendGate = AppNodeSuspensionGate()
        let channel = AppNodeTransferChannel(sendGate: sendGate)
        client.stageTransfer(channel: channel)
        client.emitPresence([
            peerPresence(
                "compat-transfer-peer", label: "Compatibility peer", transport: .lan,
                canReceiveSessionTransfer: true)
        ])
        let move = Task { () -> Error? in
            do {
                try await fixture.store.moveSession(movingSession, to: "compat-transfer-peer")
                return nil
            } catch {
                return error
            }
        }
        await channel.sendEntered.waitUntilCount()

        let compatibilityEngine = hydrangeaStoredProperty(
            fixture.store, "_compatibilityTransferEngine")
        #expect(compatibilityEngine.found && !compatibilityEngine.isNil)
        #expect((await node.transferClaimAuthority.snapshot()).sessionIDs.isEmpty)
        #expect(!(await fixture.store.capturableSessions().map(\.sessionID))
            .contains(movingSession.rawValue))

        await sendGate.release()
        #expect(await move.value != nil)
        #expect((await fixture.store.capturableSessions().map(\.sessionID))
            .contains(movingSession.rawValue))
        await fixture.store.stopSyncServer()
    }

    @Test func replicationProducerLifecycleHasSingleOwnersAndRestartKeepsProducer() async throws {
        let projectUUID = UUID()
        let head = appNodeHead(projectUUID: projectUUID, snapshotSeq: 1)
        let runtime = AppHydrangeaNodeRuntime(
            durabilityEmittedHead: head, lanSucceeds: true)
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            runtime.replaceDependencies(appStore: store, live: live)
        }
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture(rollout: .replicationProducer)
        defer { fixture.cleanup() }
        // Launch order: arbitration is activated before the sync server, as production does — under
        // Phase 3 the app's lock collaborators are bootstraps the node overwrites, so activating
        // after the node would put the fail-closed ones back (see "Phase 3 lock routing" below).
        await fixture.store.activateConflictArbitration()
        await fixture.store.startSyncServer()
        let node = try #require(fixture.store.hydrangeaNode)
        let durability = try #require(runtime.durability())
        await runtime.clock.waitUntilSleeping(2)

        #expect(fixture.store.hydrangeaDurabilityRoute == .node)
        #expect(fixture.store.hydrangeaNodeClientOwnership == .nodeOwned)
        #expect(runtime.durabilityFactoryCount() == 1)
        #expect(durability.snapshot().activations == 1)
        #expect(runtime.clientRuntime()?.snapshot().headObserverInstalls == 1)
        #expect(fixture.store.transcriptSyncCoordinator != nil)
        #expect(fixture.store.transcriptSyncTicker != nil)
        #expect(fixture.store.hydrangeaDurabilityDiagnostics.state == .running)
        let appService = hydrangeaStoredProperty(
            fixture.store, "compatibilityHydrangeaService")
        let appProducer = hydrangeaStoredProperty(fixture.store, "hydrangeaTicker")
        #expect(appService.found && appService.isNil)
        #expect(appProducer.found && appProducer.isNil)

        // The complete bridge serves durability from the node runtime without touching the lazy
        // app service; the lock trio is served by the node's authority against the same runtime
        // (which route serves it is pinned separately, below in "Phase 3 lock routing").
        let bridge = try #require(runtime.serverBridge())
        #expect(await bridge.hydrangeaHeads(projectUUID: projectUUID) == [head])
        #expect(await bridge.hydrangeaManifestBlob(
            id: head.manifestID, projectUUID: projectUUID) == Data("app-node-manifest".utf8))
        #expect(await bridge.hydrangeaShardBlob(
            id: "shard", projectUUID: projectUUID) == Data("app-node-shard".utf8))
        #expect(hydrangeaStoredProperty(
            fixture.store, "compatibilityHydrangeaService").isNil)

        let controlledRoot = (ProjectCloner.controlBase as NSString)
            .appendingPathComponent("checkpoint-2c-lock-project")
        let project = try #require(await fixture.store.addProject(
            name: "lock-project", rootPath: controlledRoot, defaultBranch: "main"))
        let lockProjectUUID = try #require(UUID(uuidString: project.id.rawValue))
        let lockRequest = HydrangeaLockRequest(
            requestID: "node-store-lock", projectUUID: lockProjectUUID,
            domainRef: "main", sessionID: "remote-lock-session", paths: ["Sources"])
        #expect(await bridge.hydrangeaLockAcquire(
            lockRequest, from: "remote-lock-owner") == .granted)
        #expect(await hydrangeaEventually {
            await MainActor.run { durability.snapshot().lockAppends >= 1 }
        })
        await bridge.hydrangeaLockRelease(lockRequest, from: "remote-lock-owner")

        await runtime.clock.releaseOne(duration: .seconds(10))
        await durability.tickEntered.waitUntilCount()
        #expect(durability.snapshot().tickOwnerDeviceIDs == [runtime.identity.hostID])
        let producerGeneration = await node.diagnostics.durabilitySnapshot()
            .producerGenerationID

        await node.restartTransports(TransportSelection(
            enabled: [.lan], directPathEnabled: true))
        #expect(await hydrangeaEventually { runtime.clientRuntimeCount() == 2 })
        #expect(runtime.durabilityFactoryCount() == 1)
        #expect(durability.snapshot().activations == 2)
        #expect(durability.snapshot().deactivations == 1)
        #expect(runtime.clientRuntime(generation: 2)?.snapshot().headObserverInstalls == 1)
        #expect(await node.diagnostics.durabilitySnapshot().producerGenerationID
            == producerGeneration)

        await fixture.store.stopSyncServer()
        #expect(durability.snapshot().deactivations == 2)
        #expect(fixture.store.hydrangeaDurabilityDiagnostics.state == .off)
        await fixture.store.startSyncServer()
        #expect(await hydrangeaEventually { runtime.clientRuntimeCount() == 3 })
        #expect(runtime.durabilityFactoryCount() == 1)
        #expect(durability.snapshot().activations == 3)

        // Exercise the real reset path rather than replacing the provider through a test seam:
        // production must drain the old owner, retain the one process-lifetime service, and stamp
        // the first post-reset pass with the freshly loaded identity.
        let sleepsBeforeReset = await runtime.clock.snapshot().started
        await fixture.store.resetHydrangeaMeshConfig()
        #expect(fixture.store.hydrangeaOwnerDeviceIDProvider.value()
            == runtime.replacementIdentity.hostID)
        #expect(runtime.durabilityFactoryCount() == 1)
        let ticksBeforeReplacement = durability.snapshot().ticks
        await runtime.clock.waitUntilSleeping(sleepsBeforeReset + 1)
        await runtime.clock.releaseOne(duration: .seconds(10))
        await durability.tickEntered.waitUntilCount(ticksBeforeReplacement + 1)
        #expect(durability.snapshot().tickOwnerDeviceIDs.last
            == runtime.replacementIdentity.hostID)
        #expect(runtime.durabilityFactoryCount() == 1)

        await fixture.store.stopSyncServer()
        #expect(durability.snapshot().deactivations == 4)
    }

    @Test func replicationProducerReconnectRoutesSuspendedTickToNewGeneration() async throws {
        let projectUUID = UUID()
        let tickGate = AppNodeSuspensionGate()
        let head = appNodeHead(projectUUID: projectUUID, snapshotSeq: 2)
        let runtime = AppHydrangeaNodeRuntime(
            durabilityTickGate: tickGate,
            durabilityEmittedHead: head,
            lanSucceeds: true)
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            runtime.replaceDependencies(appStore: store, live: live)
        }
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture(rollout: .replicationProducer)
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer()
        let node = try #require(fixture.store.hydrangeaNode)
        let durability = try #require(runtime.durability())
        await runtime.clock.waitUntilSleeping(2)
        await runtime.clock.releaseOne(duration: .seconds(10))
        await durability.tickEntered.waitUntilCount()

        await node.restartTransports(TransportSelection(
            enabled: [.lan], directPathEnabled: true))
        #expect(await hydrangeaEventually { runtime.clientRuntimeCount() == 2 })
        await tickGate.release()
        #expect(await hydrangeaEventually {
            runtime.nodeBroadcastCount(generation: 2) == 1
        })
        #expect(durability.snapshot().ticks == 1)
        #expect(durability.snapshot().headCallbacks == 1)
        #expect(runtime.nodeBroadcastCount(generation: 1) == 0)
        #expect(runtime.nodeBroadcastCount(generation: 2) == 1)

        let replacement = try #require(runtime.clientRuntime(generation: 2))
        replacement.emitPresence([
            peerPresence("new-generation-peer", label: "New generation", transport: .lan)
        ])
        await replacement.headFetchEntered.waitUntilCount()
        #expect(runtime.clientRuntime(generation: 1)?.snapshot().headFetchCalls == 0)
        #expect(replacement.snapshot().headFetchCalls == 1)
        #expect(durability.snapshot().reconciles.last == ["new-generation-peer"])

        await fixture.store.stopSyncServer()
    }

    @Test func replicationProducerStopDrainsOldHeadWorkAndFiltersTransferringSessions() async throws {
        let observeGate = AppNodeSuspensionGate()
        let head = appNodeHead(projectUUID: UUID(), snapshotSeq: 3)
        let runtime = AppHydrangeaNodeRuntime(
            durabilityObserveGate: observeGate,
            durabilityEmittedHead: head,
            lanSucceeds: true)
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            runtime.replaceDependencies(appStore: store, live: live)
        }
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture(rollout: .replicationProducer)
        defer { fixture.cleanup() }
        let project = try #require(await fixture.store.addProject(
            name: "durability-project", rootPath: fixture.repo.root, defaultBranch: "main"))
        let safeSession = try await fixture.store.createSession(
            in: project, title: "safe", prompt: "")
        let movingSession = try await fixture.store.createSession(
            in: project, title: "moving", prompt: "")

        await fixture.store.startSyncServer()
        let node = try #require(fixture.store.hydrangeaNode)
        let bridge = try #require(runtime.serverBridge())
        let durability = try #require(runtime.durability())
        let firstClient = try #require(runtime.clientRuntime())
        let transferGate = AppNodeSuspensionGate()
        let transferChannel = AppNodeTransferChannel(sendGate: transferGate)
        firstClient.stageTransfer(channel: transferChannel)
        firstClient.emitPresence([
            peerPresence(
                "transfer-peer", label: "Transfer peer", transport: .lan,
                canReceiveSessionTransfer: true)
        ])
        let move = Task { () -> Error? in
            do {
                // This is the bridge entry used by ConnectionHandler's off-loop remote request.
                // Under node durability it must select the node-hosted source engine.
                try await bridge.transferSession(movingSession, to: "transfer-peer")
                return nil
            } catch {
                return error
            }
        }
        await transferChannel.sendEntered.waitUntilCount()
        #expect(firstClient.snapshot().transferCapabilityCalls == 1)
        #expect(firstClient.snapshot().transferOpenCalls == 1)
        let compatibilityTransferEngine = hydrangeaStoredProperty(
            fixture.store, "_compatibilityTransferEngine")
        #expect(compatibilityTransferEngine.found && compatibilityTransferEngine.isNil)

        await runtime.clock.waitUntilSleeping(2)
        await runtime.clock.releaseOne(duration: .seconds(10))
        await durability.tickEntered.waitUntilCount()
        let firstBatch = try #require(durability.snapshot().tickSessions.first)
        #expect(firstBatch.map(\.sessionID) == [safeSession.rawValue])
        #expect(durability.snapshot().tickProjects.first?.map(\.uuid)
            == [UUID(uuidString: project.id.rawValue)!])
        await transferGate.release()
        #expect(await move.value != nil)
        #expect(Set(await fixture.store.capturableSessions().map(\.sessionID))
            == Set([safeSession.rawValue, movingSession.rawValue]))
        let broadcastsBeforeHeadWork = runtime.nodeBroadcastCount(generation: 1)

        let fetchGate = AppNodeSuspensionGate()
        firstClient.stageHeadFetchGate(fetchGate)
        firstClient.emitPresence([
            peerPresence("old-generation-peer", label: "Old generation", transport: .lan)
        ])
        await firstClient.headFetchEntered.waitUntilCount()
        let observer = Task {
            await firstClient.emitHydrangeaHead(head, from: "old-generation-peer")
        }
        await durability.observeEntered.waitUntilCount()

        let stopped = AppNodeCounterSignal()
        let stop = Task {
            await fixture.store.stopSyncServer()
            await stopped.record()
        }
        for _ in 0..<20 { await Task.yield() }
        #expect(await stopped.value() == 0)
        await observeGate.release()
        await observer.value
        for _ in 0..<20 { await Task.yield() }
        #expect(await stopped.value() == 0)
        await fetchGate.release()
        await stop.value
        #expect(await stopped.value() == 1)
        #expect(runtime.nodeBroadcastCount(generation: 1) == broadcastsBeforeHeadWork)

        let sleepsBeforeLocal = await runtime.clock.snapshot().started
        await node.restartTransports(TransportSelection(
            enabled: [], directPathEnabled: true))
        await node.start()
        await runtime.clock.waitUntilSleeping(sleepsBeforeLocal + 1)
        await runtime.clock.releaseOne(duration: .seconds(10))
        await durability.tickEntered.waitUntilCount(2)
        let localBatch = try #require(durability.snapshot().tickSessions.last)
        #expect(Set(localBatch.map(\.sessionID))
            == Set([safeSession.rawValue, movingSession.rawValue]))
        #expect(runtime.clientRuntimeCount() == 1)
        #expect(runtime.durabilityFactoryCount() == 1)
        #expect(hydrangeaStoredProperty(
            fixture.store, "compatibilityHydrangeaService").isNil)
        await fixture.store.stopSyncServer()
    }

    // MARK: - Phase 3 lock routing (HYDRANGEA_SDK_DESIGN §10.5)

    /// `<= .client` — the rollback half of the displaced-adapter story. The bridge adapter forwards
    /// the wire lock trio to `AppStore`, which is observable WITHOUT a spy: the app's own origin map
    /// (`remoteLockSessions`) is what records the §17.5 binding, and the node's authority — which
    /// exists on this route, it is simply not consulted — never learns the session.
    @Test func clientRouteKeepsTheWireLockTrioInsideTheApp() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            runtime.replaceDependencies(appStore: store, live: live)
        }
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture(rollout: .client)
        defer { fixture.cleanup() }
        // Launch order, and it is load-bearing on the node route (see the next test): the app
        // installs its collaborators once, BEFORE any node exists, and the node's authority
        // overwrites its three when the producer goes live.
        await fixture.store.activateConflictArbitration()
        await fixture.store.startSyncServer()
        let node = try #require(fixture.store.hydrangeaNode)
        let bridge = try #require(runtime.serverBridge())
        #expect(fixture.store.hydrangeaDurabilityRoute == .compatibilityService)

        let project = try #require(await fixture.store.addProject(
            name: "client-lock-project", rootPath: fixture.repo.root, defaultBranch: "main"))
        let session = SessionID(rawValue: "client-route-session")
        let projectUUID = try #require(UUID(uuidString: project.id.rawValue))
        let request = HydrangeaLockRequest(
            requestID: "client-route-lock", projectUUID: projectUUID,
            domainRef: "main", sessionID: session.rawValue, paths: ["Sources"])

        #expect(await bridge.hydrangeaLockAcquire(request, from: "client-route-owner") == .granted)
        #expect(try #require(hydrangeaStoredCount(fixture.store, "remoteLockSessions")) == 1)
        #expect(await node.lockSessionIsRemote(session) == false)
        #expect(await fixture.store.lockManager.heldPaths(session) == ["Sources"])

        // A path-scoped release frees the files but KEEPS the origin record — the binding is
        // dropped only by the whole-session form, so an editor releasing one path at a time
        // doesn't hand its own session id back to any peer that names it.
        await bridge.hydrangeaLockRelease(request, from: "client-route-owner")
        #expect(await fixture.store.lockManager.heldPaths(session).isEmpty)
        #expect(try #require(hydrangeaStoredCount(fixture.store, "remoteLockSessions")) == 1)
        await bridge.hydrangeaLockRelease(
            HydrangeaLockRequest(
                requestID: "client-route-release-all", projectUUID: projectUUID,
                domainRef: "main", sessionID: session.rawValue, paths: nil),
            from: "client-route-owner")
        #expect(try #require(hydrangeaStoredCount(fixture.store, "remoteLockSessions")) == 0)
        await fixture.store.stopSyncServer()
    }

    /// `.replicationProducer` — the same three calls, served by the node. `AppStore`'s wire trio is
    /// never entered (its origin map stays empty while the node's authority answers "remote"), the
    /// ledger append lands on the node's durability runtime, and the fail-closed `{ _ in false }`
    /// fence bootstrap the app installed at launch has been overwritten by the authority's own
    /// check — a fenced release that frees its path is only possible once that swap happened.
    @Test func replicationProducerServesTheWireLockTrioFromTheNode() async throws {
        let projectUUID = UUID()
        let head = appNodeHead(projectUUID: projectUUID, snapshotSeq: 7)
        let runtime = AppHydrangeaNodeRuntime(durabilityEmittedHead: head, lanSucceeds: true)
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            runtime.replaceDependencies(appStore: store, live: live)
        }
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture(rollout: .replicationProducer)
        defer { fixture.cleanup() }
        // Production order (`NucleicApp.swift:340`, `NucleicHeadless.loadPersistentState`): the app
        // installs its fail-closed bootstraps at launch and the node overwrites them when its
        // producer starts. Running `activateConflictArbitration()` AFTER the server would reinstate
        // `setFenceCheck { _ in false }` over the authority's, and the fenced release below is
        // exactly what would then hang — which is why this ordering is written out, not incidental.
        await fixture.store.activateConflictArbitration()
        await fixture.store.startSyncServer()
        let node = try #require(fixture.store.hydrangeaNode)
        let durability = try #require(runtime.durability())
        await runtime.clock.waitUntilSleeping(2)
        #expect(fixture.store.hydrangeaDurabilityRoute == .node)

        // Under the Control base, so the project is `isNucleicControlled` and the authority's
        // ledger resolution has a project to attribute the append to (§17.2).
        let controlledRoot = (ProjectCloner.controlBase as NSString)
            .appendingPathComponent("phase3-node-lock-project")
        let project = try #require(await fixture.store.addProject(
            name: "node-lock-project", rootPath: controlledRoot, defaultBranch: "main"))
        let bridge = try #require(runtime.serverBridge())
        let session = SessionID(rawValue: "node-route-session")
        let lockProjectUUID = try #require(UUID(uuidString: project.id.rawValue))
        let request = HydrangeaLockRequest(
            requestID: "node-route-lock", projectUUID: lockProjectUUID,
            domainRef: "main", sessionID: session.rawValue, paths: ["Sources"])

        #expect(await bridge.hydrangeaLockWouldBlock(request, from: "node-route-owner") == false)
        #expect(await bridge.hydrangeaLockAcquire(request, from: "node-route-owner") == .granted)
        // The app never saw the acquire; the node's authority owns the binding now.
        #expect(try #require(hydrangeaStoredCount(fixture.store, "remoteLockSessions")) == 0)
        #expect(await node.lockSessionIsRemote(session))
        #expect(await fixture.store.lockManager.heldPaths(session) == ["Sources"])
        #expect(await hydrangeaEventually {
            await MainActor.run { durability.snapshot().lockAppends >= 1 }
        })

        // The fence check is the node's: this fake runtime answers "satisfied", so the path leaves
        // `releasing` inside the release itself. Under the app's `{ _ in false }` bootstrap the same
        // call would park "Sources" indefinitely — that contrast IS the assertion.
        await fixture.store.lockManager.release(
            session, paths: ["Sources"], requiredHeads: [head])
        #expect(await fixture.store.lockManager.allReleasingPaths().isEmpty)
        #expect(await fixture.store.lockManager.heldPaths(session).isEmpty)

        await bridge.hydrangeaLockRelease(
            HydrangeaLockRequest(
                requestID: "node-route-release-all", projectUUID: lockProjectUUID,
                domainRef: "main", sessionID: session.rawValue, paths: nil),
            from: "node-route-owner")
        #expect(await node.lockSessionIsRemote(session) == false)
        await fixture.store.stopSyncServer()
    }

    /// §3.2's top risk: a SECOND lock table in the process. The node must borrow the app's engine,
    /// so this asserts reference identity against the LIVE dependency literal with no override
    /// installed (A10 — asserting through the fixture override would pin the fixture), and then that
    /// the override path forwards the same instance rather than substituting one.
    @Test func nodeBorrowsTheAppsOneLockEngine() async throws {
        let live = try await AppStoreHydrangeaFixture(rollout: .replicationProducer)
        defer { live.cleanup() }
        #expect(AppStore.hydrangeaNodeServerDependenciesOverride == nil)
        let liveNode = live.store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await liveNode.serverDependencies.lockEngine === live.store.lockManager)

        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, dependencies in
            runtime.replaceDependencies(appStore: store, live: dependencies)
        }
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }
        let overridden = try await AppStoreHydrangeaFixture(rollout: .replicationProducer)
        defer { overridden.cleanup() }
        let overriddenNode = overridden.store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await overriddenNode.serverDependencies.lockEngine === overridden.store.lockManager)
        #expect(await overriddenNode.serverDependencies.lockEngine !== live.store.lockManager)
    }

    /// §13.0's refutation target for the lock-context batch: for every id in `controllers.keys`
    /// there is a context naming it with `liveness == .liveController`.
    ///
    /// Under the node route this batch IS the §17.5 locality oracle. A live session missing from it
    /// reads to the authority as "not running here", which is the exact input that turns refusal 1
    /// off — the peer then acquires under that id, becomes its recorded origin, and can release its
    /// files mid-edit. The builder suspends once per controller (`await controller.session`), so
    /// nothing but its final unconditional completeness sweep keeps the set whole; this pins the
    /// property that sweep exists for. It does not reproduce the interleaving itself: a controller
    /// registering inside one of those suspensions is a timing window, and a test that raced it
    /// would be load-sensitive rather than a gate.
    @Test func everyLiveControllerAppearsInTheLockContextBatch() async throws {
        let fixture = try await AppStoreHydrangeaFixture(
            rollout: .replicationProducer, controlled: true)
        defer { fixture.cleanup() }
        let project = try #require(await fixture.store.addProject(
            name: "lock-context-batch", rootPath: fixture.repo.root, defaultBranch: "main"))
        let first = try await fixture.store.createSession(
            in: project, title: "first", prompt: "", startRun: false)
        let second = try await fixture.store.createSession(
            in: project, title: "second", prompt: "", startRun: false)
        // Assert the precondition rather than assuming it: without live controllers the check below
        // would pass vacuously, which is the one way this gate could rot silently.
        #expect(fixture.store.hasControllerForTesting(first))
        #expect(fixture.store.hasControllerForTesting(second))

        let contexts = await fixture.store.hydrangeaLockContextBatch()
        let live = Set(
            contexts.flatMap(\.sessions)
                .filter { $0.liveness == .liveController }
                .map(\.sessionID))
        #expect(live.contains(first.rawValue))
        #expect(live.contains(second.rawValue))
    }

    /// Invariant 42, the observable consequence of that single instance: two Orchestra siblings sent
    /// at the same file under `.replicationProducer` both proceed, because `poll(D)`'s per-pass
    /// `reservedBySession` sees ONE holder of record — the supervisor — on the one table the node
    /// arbitrates in. A second engine would put the second worker in a queue behind the first.
    @Test func siblingWorkersShareTheNodesEngineUnderTheProducerRoute() async throws {
        let runtime = AppHydrangeaNodeRuntime(
            durabilityRemoteLockAuthority: nil, lanSucceeds: true)
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            runtime.replaceDependencies(appStore: store, live: live)
        }
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture(
            rollout: .replicationProducer, controlled: true)
        defer { fixture.cleanup() }
        await fixture.store.activateConflictArbitration()
        await fixture.store.startSyncServer()
        let node = try #require(fixture.store.hydrangeaNode)

        let project = try #require(await fixture.store.addProject(
            name: "orchestra-lock-project", rootPath: fixture.repo.root, defaultBranch: "main"))
        // One slot, already taken: every worker spawned below parks with its scope recorded, which
        // is the live mid-fan-out state these assertions are about.
        fixture.store.defaultOrchestraMaxConcurrentWorkers = 1
        #expect(await fixture.store.acquireOrchestraWorkerSlot())
        let supervisorID = try await fixture.store.createSession(
            in: project, title: "supervisor", prompt: "",
            effort: OrchestrationMode.effortSentinel)
        let supervisor = try #require(await fixture.store.liveSnapshot(supervisorID)).session
        let first = await fixture.store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "top", prompt: "edit the top",
                files: [OrchestraFileScope(path: "shared.txt", region: "the header")]),
            parent: supervisor, project: project)
        let second = await fixture.store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "bottom", prompt: "edit the bottom",
                files: [OrchestraFileScope(path: "shared.txt", region: "the footer")]),
            parent: supervisor, project: project)
        guard case .spawned(let workerA, _, _) = first,
            case .spawned(let workerB, _, _) = second
        else {
            Issue.record("expected two spawned workers, got \(first) / \(second)")
            return
        }

        #expect(await fixture.store.arbitrate(
            sessionID: workerA, task: "edit", files: ["shared.txt"]).resolution == .proceed)
        #expect(await fixture.store.arbitrate(
            sessionID: workerB, task: "edit", files: ["shared.txt"]).resolution == .proceed)
        #expect(fixture.store.sessionsWaitingForAccess.isEmpty)
        // Read the hold back through the NODE's engine reference, not the app's: same actor, so the
        // supervisor's paths are visible from both ends of the borrow.
        let nodeEngine = await node.serverDependencies.lockEngine
        #expect(await nodeEngine.heldPaths(supervisorID) == ["shared.txt"])
        #expect(await nodeEngine.heldPaths(workerA).isEmpty)
        #expect(await nodeEngine.heldPaths(workerB).isEmpty)

        await fixture.store.teardownOrchestra(supervisor: supervisorID)
        fixture.store.releaseOrchestraWorkerSlot()
        await fixture.store.stopSyncServer()
    }

    /// Invariant 29 (§13.7): a landing-driven release under `.replicationProducer` frees its path
    /// within the SAME `poll(D)` pass the release runs — the waiter is resumed by the time
    /// `release(_:paths:requiredHeads:)` returns, with no extra `recheckFences()` in between. This
    /// is what a fence that never resolves (or a node that installs its check but forgets the pump)
    /// would turn into an indefinite park.
    @Test func landingReleaseFreesTheWaiterInTheSamePollPass() async throws {
        let projectUUID = UUID()
        let head = appNodeHead(projectUUID: projectUUID, snapshotSeq: 8)
        let runtime = AppHydrangeaNodeRuntime(durabilityEmittedHead: head, lanSucceeds: true)
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            runtime.replaceDependencies(appStore: store, live: live)
        }
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture(rollout: .replicationProducer)
        defer { fixture.cleanup() }
        let project = try #require(await fixture.store.addProject(
            name: "fence-latency-project", rootPath: fixture.repo.root, defaultBranch: "main"))
        let waiterID = try await fixture.store.createSession(
            in: project, title: "waiter", prompt: "")
        await fixture.store.activateConflictArbitration()
        await fixture.store.startSyncServer()
        let bridge = try #require(runtime.serverBridge())

        // The holder is a wire-arbitrated session — it has no controller here BY DESIGN, so the
        // app's reap sweep must leave it alone while the local waiter queues behind it.
        let holder = SessionID(rawValue: "landing-holder-session")
        let request = HydrangeaLockRequest(
            requestID: "landing-holder-lock",
            projectUUID: try #require(UUID(uuidString: project.id.rawValue)),
            domainRef: "main", sessionID: holder.rawValue, paths: ["Sources"])
        #expect(await bridge.hydrangeaLockAcquire(request, from: "landing-owner") == .granted)

        let domain = LockDomain("main")
        let waiter = Task { [engine = fixture.store.lockManager] in
            await engine.acquire(waiterID, domain: domain, files: ["Sources"])
        }
        #expect(await hydrangeaEventually {
            await fixture.store.lockManager.isWaiting(waiterID)
        })

        await fixture.store.lockManager.release(
            holder, paths: ["Sources"], requiredHeads: [head])
        #expect(await fixture.store.lockManager.allReleasingPaths().isEmpty)
        #expect(await waiter.value == .granted)
        #expect(await fixture.store.lockManager.heldPaths(waiterID) == ["Sources"])

        await fixture.store.lockManager.releaseAll(waiterID)
        await fixture.store.stopSyncServer()
    }

    // MARK: Matrix helpers

    private func appNodeHead(projectUUID: UUID, snapshotSeq: UInt64) -> HydrangeaHead {
        HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .history),
            manifestID: "app-manifest-\(snapshotSeq)",
            ownerGeneration: 1,
            snapshotSeq: snapshotSeq)
    }

    private func macDevice(
        _ deviceID: String, label: String, pairedAt: TimeInterval
    ) -> PairedDevice {
        PairedDevice(
            deviceID: deviceID,
            label: label,
            staticPublicKey: Data(deviceID.utf8),
            pairedAt: Date(timeIntervalSince1970: 1_700_000_000 + pairedAt),
            kind: .mac)
    }

    private func peerPresence(
        _ deviceID: String,
        label: String,
        transport: SyncTransportHint? = nil,
        canReceiveSessionTransfer: Bool = false
    ) -> PeerClient.PeerPresence {
        PeerClient.PeerPresence(
            deviceID: deviceID,
            label: label,
            kind: .mac,
            connected: true,
            transport: transport,
            canReceiveSessionTransfer: canReceiveSessionTransfer,
            canAcknowledgeDispatch: true)
    }

    private func sentCommandLabel(_ command: AppNodeSentCommand) -> String {
        switch command.kind {
        case .chat: "chat"
        case .project: "project"
        case .listSessions: "listSessions"
        case .listDashboard: "listDashboard"
        case .other: "other"
        }
    }

    private func requestID(of command: AppNodeSentCommand) -> String? {
        switch command.kind {
        case .chat(let requestID), .project(let requestID): requestID
        default: nil
        }
    }
}
