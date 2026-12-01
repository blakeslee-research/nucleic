import Foundation
import Testing
import HydrangeaContinuity
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaCore
@testable import HydrangeaMesh
@testable import HydrangeaNode
@testable import NucleicCore

@MainActor
@Suite(
    "AppStore HydrangeaNode lifecycle", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride, .hostGitTestTrust)
struct AppStoreHydrangeaNodeLifecycleTests {
    @Test func uiPairingActionApprovesCancelsAndRejectsStaleRequestIDs() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        runtime.installOverride()
        defer {
            AppStore.hydrangeaNodeServerDependenciesOverride = nil
        }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let supplemental = AppLifecycleListener()
        await fixture.store.startSyncServer(additionalListeners: [supplemental])

        await fixture.store.beginPairing()
        let node = try #require(fixture.store.hydrangeaNode)
        let diagnostics = await node.diagnostics.serverSnapshot()
        let window = try #require(diagnostics.pairingWindow)
        #expect(fixture.store.pairingQR == window.qrString)
        #expect(fixture.store.hydrangeaNodePairingWindowID == window.id)

        let staticKey = Data(repeating: 0x2a, count: 32)
        let firstResponse = Task {
            await runtime.requestInboundPairing(
                deviceID: "same-mac",
                label: "First Name",
                staticPublicKey: staticKey)
        }
        #expect(await hydrangeaEventually {
            await MainActor.run {
                fixture.store.pendingMacPairRequest?.deviceID == "same-mac"
            }
        })
        let firstRequest = try #require(fixture.store.pendingMacPairRequest)
        #expect(firstRequest.fingerprint == "544E 62CE E803 3709")

        fixture.store.answerPendingMacPairing(true, requestID: UUID())
        #expect(fixture.store.macPairApprovalState == .awaiting(firstRequest))
        #expect(fixture.store.pendingMacPairRequest == firstRequest)

        // Claiming Join hides the surface before its response task can suspend. A competing local
        // dismissal/Cancel for the same alert therefore cannot turn the approval into a decline.
        fixture.store.answerPendingMacPairing(true, requestID: firstRequest.requestID)
        #expect(fixture.store.pendingMacPairRequest == nil)
        #expect(fixture.store.macPairApprovalState == .submitting(firstRequest, approved: true))
        fixture.store.answerPendingMacPairing(false, requestID: firstRequest.requestID)
        #expect(fixture.store.macPairApprovalState == .submitting(firstRequest, approved: true))
        #expect(await firstResponse.value)
        #expect(await hydrangeaEventually {
            await MainActor.run { fixture.store.macPairApprovalState == .closed }
        })

        let newerResponse = Task {
            await runtime.requestInboundPairing(
                deviceID: "same-mac",
                label: "New Name",
                staticPublicKey: staticKey)
        }
        #expect(await hydrangeaEventually {
            await MainActor.run {
                fixture.store.pendingMacPairRequest?.label == "New Name"
            }
        })
        let newerRequest = try #require(fixture.store.pendingMacPairRequest)
        #expect(newerRequest.requestID != firstRequest.requestID)

        // Correlation is the request ID, not the reused device ID.
        fixture.store.answerPendingMacPairing(true, requestID: firstRequest.requestID)
        #expect(fixture.store.macPairApprovalState == .awaiting(newerRequest))
        #expect(fixture.store.pendingMacPairRequest == newerRequest)

        fixture.store.answerPendingMacPairing(false, requestID: newerRequest.requestID)
        #expect(await newerResponse.value == false)
        #expect(await hydrangeaEventually {
            await MainActor.run { fixture.store.macPairApprovalState == .closed }
        })

        await fixture.store.stopSyncServer()
    }

    @Test func nodeFirstWriterWinsAgainstLocalRemoteTimeoutAndWindowClose() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        await fixture.store.beginPairing()
        let node = try #require(fixture.store.hydrangeaNode)
        let bridge = try #require(runtime.serverBridge())

        let remoteWins = Task {
            await runtime.requestInboundPairing(deviceID: "remote-wins", label: "Remote")
        }
        #expect(await hydrangeaEventually {
            await MainActor.run {
                fixture.store.pendingMacPairRequest?.deviceID == "remote-wins"
            }
        })
        let remoteRequest = try #require(fixture.store.pendingMacPairRequest)
        await bridge.respondToMacPairing(
            deviceID: "remote-wins", requestID: nil, approve: true)
        await bridge.respondToMacPairing(
            deviceID: "remote-wins", requestID: UUID(), approve: true)
        #expect(fixture.store.pendingMacPairRequest == remoteRequest)
        #expect(fixture.store.macPairApprovalState == .awaiting(remoteRequest))
        await bridge.respondToMacPairing(
            deviceID: "remote-wins", requestID: remoteRequest.requestID, approve: false)
        #expect(await remoteWins.value == false)
        #expect(await hydrangeaEventually {
            await MainActor.run { fixture.store.macPairApprovalState == .closed }
        })
        fixture.store.answerPendingMacPairing(true, requestID: remoteRequest.requestID)
        #expect(fixture.store.macPairApprovalState == .closed)

        let timeoutWins = Task {
            await runtime.requestInboundPairing(deviceID: "timeout-wins", label: "Timeout")
        }
        #expect(await hydrangeaEventually {
            await MainActor.run {
                fixture.store.pendingMacPairRequest?.deviceID == "timeout-wins"
            }
        })
        let timeoutRequest = try #require(fixture.store.pendingMacPairRequest)
        let pending = try #require(await node.pendingInboundPairing)
        await node.timeoutInboundPairing(
            requestID: pending.request.requestID,
            generationID: pending.generationID)
        #expect(await timeoutWins.value == false)
        #expect(await hydrangeaEventually {
            await MainActor.run { fixture.store.macPairApprovalState == .closed }
        })
        fixture.store.answerPendingMacPairing(true, requestID: timeoutRequest.requestID)
        #expect(fixture.store.macPairApprovalState == .closed)

        let closeWins = Task {
            await runtime.requestInboundPairing(deviceID: "close-wins", label: "Close")
        }
        #expect(await hydrangeaEventually {
            await MainActor.run {
                fixture.store.pendingMacPairRequest?.deviceID == "close-wins"
            }
        })
        let closeRequest = try #require(fixture.store.pendingMacPairRequest)
        let window = try #require((await node.diagnostics.serverSnapshot()).pairingWindow)
        await node.closePairingWindow(id: window.id)
        #expect(await closeWins.value == false)
        #expect(await hydrangeaEventually {
            await MainActor.run { fixture.store.macPairApprovalState == .closed }
        })
        fixture.store.answerPendingMacPairing(true, requestID: closeRequest.requestID)
        #expect(fixture.store.macPairApprovalState == .closed)

        await fixture.store.stopSyncServer()
    }

    @Test func unavailableNodeClosesClaimedPairingAndSurfacesError() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let request = MacPairRequest(
            requestID: UUID(),
            deviceID: "departed-host",
            label: "Departed Mac",
            staticPublicKey: Data(repeating: 0x44, count: 32),
            kind: .mac)
        fixture.store.macPairApprovalState = .awaiting(request)
        fixture.store.pendingMacPairRequest = request

        fixture.store.answerPendingMacPairing(true, requestID: request.requestID)

        #expect(fixture.store.macPairApprovalState == .closed)
        #expect(fixture.store.pendingMacPairRequest == nil)
        #expect(fixture.store.lastError?.contains("pairing service stopped") == true)
        #expect(fixture.store.retiredMacPairRequestIDs.contains(request.requestID))
    }

    @Test func retiredPairingRequestIDsStayBoundedAndBlockRecentLateProjection() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let requestIDs = (0...AppStore.retiredMacPairRequestIDLimit).map { _ in UUID() }

        for requestID in requestIDs {
            fixture.store.retireMacPairRequestID(requestID)
        }
        // Duplicate closures do not consume FIFO capacity or perturb eviction order.
        fixture.store.retireMacPairRequestID(requestIDs.last!)

        #expect(fixture.store.retiredMacPairRequestIDs.count == AppStore.retiredMacPairRequestIDLimit)
        #expect(!fixture.store.retiredMacPairRequestIDs.contains(requestIDs.first!))
        #expect(fixture.store.retiredMacPairRequestIDs.contains(requestIDs.last!))

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        await fixture.store.foldHydrangeaNode(event: .inboundPairingRequested(
            HydrangeaInboundPairingRequest(
                requestID: requestIDs.last!,
                deviceID: "late-device",
                label: "Late callback",
                requestedAt: now,
                deadline: now.addingTimeInterval(120))))
        #expect(fixture.store.macPairApprovalState == .closed)
        #expect(fixture.store.pendingMacPairRequest == nil)
    }

    // MARK: - Checkpoint 2b: node-owned mesh membership and peer state
    //
    // The node owns `PeerClient`; the app holds no dialer of its own. Everything below asserts
    // that the app's membership and peer surfaces are exactly what the node hands it — no more,
    // and never from a retired generation.

    @Test func leaveMeshPurgesRemoteArtifactsWhileMeshIsStopped() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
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

    @Test func leaveMeshTombstonesAndPurgesWhileMeshIsRunning() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer {
            AppStore.hydrangeaNodeServerDependenciesOverride = nil
        }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        let deviceID = "mesh-on-mac"
        let device = macDevice(deviceID, label: "Online Mac", pairedAt: 1)
        await runtime.pairedStore.upsert(device)
        fixture.store.pairedDevices = [device]
        let sessionID = try await fixture.seedRemoteArtifacts(deviceID: deviceID)

        await fixture.store.leaveMesh()

        #expect(
            await runtime.pairedStore.isTombstoned(deviceID),
            nodeDiagnostics(fixture, runtime))
        #expect(await !fixture.hasMirror(sessionID: sessionID))
        #expect(try await !fixture.hasCasts(deviceID: deviceID))
        #expect(await hydrangeaEventually {
            await MainActor.run { fixture.store.pairedDevices.isEmpty }
        })
        await fixture.store.stopSyncServer()
    }

    /// Gate A, app-level variant: `meshPeers` is fed by the node's peer snapshots, and a late
    /// emission from a *retired* generation can never repopulate it.
    @Test func foldsNodePeerSnapshotsAndIgnoresRetiredGenerations() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer {
            AppStore.hydrangeaNodeServerDependenciesOverride = nil
        }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])

        let first = try #require(
            runtime.clientRuntime(generation: 1), nodeDiagnostics(fixture, runtime))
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

    /// `joinMesh` / `revokeDevice` / `leaveMesh` all route through the node's client — including
    /// `leaveMesh`, which checkpoint 2b switched off the app's direct `syncHost` path.
    @Test func routesMembershipWrappersThroughTheNode() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        runtime.installOverride()
        defer {
            AppStore.hydrangeaNodeServerDependenciesOverride = nil
        }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer()
        let client = try #require(runtime.clientRuntime(), nodeDiagnostics(fixture, runtime))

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

        // Identity reset drains in-flight production, invalidates the shared provider, and
        // installs the replacement before reopening the same process-lifetime service.
        #expect(fixture.store.hydrangeaOwnerDeviceIDProvider.value() == runtime.identity.hostID)
        await fixture.store.resetHydrangeaMeshConfig()
        #expect(fixture.store.hydrangeaOwnerDeviceIDProvider.value()
            == runtime.replacementIdentity.hostID)

        await fixture.store.stopSyncServer()
    }

    /// A mesh dispatch is sent by the *node's* client runtime, and every correlated request along
    /// the way carries an id minted there — the app contributes no request of its own.
    @Test func routesDispatchAndCorrelationThroughTheNode() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer {
            AppStore.hydrangeaNodeServerDependenciesOverride = nil
        }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        // A cloneable origin makes the peer an eligible *cloner*, so one dispatch exercises both
        // node-routed request kinds: `createProject`, then `startChat` into the cloned project.
        let cloneURL = try await fixture.repo.addPublishablePlaceholderOrigin(
            repository: "node-routing")
        let project = try #require(await fixture.store.addProject(
            name: "demo", rootPath: fixture.repo.root, defaultBranch: "main"))
        // Pin the descriptor so the scorer runs off a cached repo identity rather than a git probe.
        fixture.store.projectDescriptorCache[project.id] = ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: "root-commit",
            normalizedRemote: nil, defaultBranch: "main", cloneURL: cloneURL)

        let peerID = "peer-runner"
        let runner = RunnerPresence(
            hostName: "Runner", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, backends: [], projects: [], canCreateProjects: true,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        // Placement is the node's, and the node's runner table is fed by casts: it seeds from the
        // cast store when the client generation starts (`HydrangeaClientLifecycle.applyPresenceSeed`,
        // merged when the detached read lands), so the card must be published before the node comes
        // up. `runnerPresenceByHost` is now only the app's rendering mirror — writing it would tell
        // the placer nothing.
        _ = try await fixture.database.ingestCasts([WireCast(
            originHostID: peerID,
            channel: MeshCastChannel.runnerPresence,
            castSeq: 1,
            mode: .state,
            key: peerID,
            typeID: RunnerPresence.typeID,
            payload: try #require(runner.encodedCastPayload()),
            sentAt: Date(timeIntervalSince1970: 1_700_000_000))])

        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        let client = try #require(runtime.clientRuntime(), nodeDiagnostics(fixture, runtime))

        // Liveness reaches the app only through the node's presence fold — the same path the
        // gate-A case pins.
        client.emitPresence([peerPresence(peerID, label: "Runner")])
        #expect(await hydrangeaEventually {
            await MainActor.run { fixture.store.meshPeers.contains { $0.deviceID == peerID } }
        })
        // The durable seed no longer gates the node's start: it lands beside it, and the node's
        // `.runnerPresenceChanged` reaches the app's mirror when it does. Dispatch waits for it.
        #expect(await hydrangeaEventually {
            await MainActor.run { fixture.store.runnerPresenceByHost[peerID] != nil }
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
        #expect(client.recordedCreateProjectRequests().map(\.gitURL) == [cloneURL])
        // Each correlated request carried its own id — the chat is not a replay of the clone.
        let correlated = sent.compactMap(requestID(of:))
        #expect(correlated.count == 2)
        #expect(Set(correlated).count == 2)

        await fixture.store.stopSyncServer()
    }

    /// A reachable peer that has not proved unified-projection readiness is never a dispatch
    /// destination. The scorer's eligibility test reads `projectionHostIsReady` off the node's
    /// candidate snapshot, which the host fills from `HydrangeaPlacementFacts.readyHostIDs`, so the
    /// refusal happens in every tier — including the clone tier this fixture would otherwise take.
    /// Unknown readiness fails closed: the chat parks rather than landing on a host whose rows the
    /// viewer is already hard-blocking behind "Update Nucleic on <Mac>".
    @Test func anUnreadyPeerIsNeverADispatchDestination() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer {
            AppStore.hydrangeaNodeServerDependenciesOverride = nil
        }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let cloneURL = try await fixture.repo.addPublishablePlaceholderOrigin(
            repository: "unready-routing")
        let project = try #require(await fixture.store.addProject(
            name: "demo", rootPath: fixture.repo.root, defaultBranch: "main"))
        fixture.store.projectDescriptorCache[project.id] = ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: "root-commit",
            normalizedRemote: nil, defaultBranch: "main", cloneURL: cloneURL)

        let peerID = "peer-unready"
        let runner = RunnerPresence(
            hostName: "Unready", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, backends: [], projects: [], canCreateProjects: true,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        _ = try await fixture.database.ingestCasts([WireCast(
            originHostID: peerID,
            channel: MeshCastChannel.runnerPresence,
            castSeq: 1,
            mode: .state,
            key: peerID,
            typeID: RunnerPresence.typeID,
            payload: try #require(runner.encodedCastPayload()),
            sentAt: Date(timeIntervalSince1970: 1_700_000_000))])

        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        let client = try #require(runtime.clientRuntime(), nodeDiagnostics(fixture, runtime))

        // Everything the ready case has *except* readiness: live, acknowledging dispatch, and
        // advertising a runner card that can create projects from the clone URL.
        client.emitPresence([unreadyPeerPresence(peerID, label: "Unready")])
        #expect(await hydrangeaEventually {
            await MainActor.run { fixture.store.meshPeers.contains { $0.deviceID == peerID } }
        })
        #expect(!fixture.store.projectionHostIsReady(peerID))

        client.autoAnswerProjectCreated { requestID in
            WireProjectCreated(requestID: requestID, projectID: ProjectID.generate(), name: "demo")
        }
        client.autoAnswerChat { requestID in
            WireChatStarted(requestID: requestID, sessionID: SessionID(rawValue: "never-landed"))
        }

        let landing = await fixture.store.dispatchChatToMesh(project: project, message: "hello")
        #expect(landing?.hostID == nil)
        // Not merely unanswered — nothing was ever offered to the peer.
        let sent = client.snapshot().sentCommands.map(sentCommandLabel)
        #expect(!sent.contains("project"))
        #expect(!sent.contains("chat"))
        #expect(client.recordedCreateProjectRequests().isEmpty)

        await fixture.store.stopSyncServer()
    }

    // MARK: - Checkpoint 2c: node-owned durability production
    //
    // The node owns the durability producer outright — there is no app-side producer to fall back
    // to, so each test below pins one owner, one generation-scoped tick route, and one drain.

    @Test func durabilityLifecycleHasSingleOwnersAndRestartKeepsProducer() async throws {
        let projectUUID = UUID()
        let head = appNodeHead(projectUUID: projectUUID, snapshotSeq: 1)
        let runtime = AppHydrangeaNodeRuntime(
            durabilityEmittedHead: head, lanSucceeds: true)
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        // Launch order: arbitration is activated before the sync server, as production does — under
        // Phase 3 the app's lock collaborators are bootstraps the node overwrites, so activating
        // after the node would put the fail-closed ones back (see "Phase 3 lock routing" below).
        await fixture.store.activateConflictArbitration()
        await fixture.store.startSyncServer()
        let node = try #require(fixture.store.hydrangeaNode)
        let durability = try #require(runtime.durability(), nodeDiagnostics(fixture, runtime))
        await runtime.clock.waitUntilSleeping(2)

        #expect(runtime.durabilityFactoryCount() == 1)
        #expect(durability.snapshot().activations == 1)
        #expect(runtime.clientRuntime()?.snapshot().headObserverInstalls == 1)
        // Mirroring is node-owned (Phase 5), so the app installs neither the coordinator nor the
        // 90 s ticker and the borrowed store has exactly one driver.
        #expect(fixture.store.transcriptSyncCoordinator == nil)
        #expect(fixture.store.transcriptSyncTicker == nil)
        #expect(fixture.store.hydrangeaDurabilityDiagnostics.state == .running)

        // The complete bridge serves durability from the node runtime; the lock trio is served by
        // the node's authority against the same runtime (which route serves it is pinned
        // separately, below in "Phase 3 lock routing").
        let bridge = try #require(runtime.serverBridge())
        #expect(await bridge.hydrangeaHeads(projectUUID: projectUUID) == [head])
        #expect(await bridge.hydrangeaManifestBlob(
            id: head.manifestID, projectUUID: projectUUID) == Data("app-node-manifest".utf8))
        #expect(await bridge.hydrangeaShardBlob(
            id: "shard", projectUUID: projectUUID) == Data("app-node-shard".utf8))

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
        #expect(await bridge.hydrangeaLockRelease(
            lockRequest, from: "remote-lock-owner"))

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

    @Test func reconnectRoutesSuspendedTickToNewGeneration() async throws {
        let projectUUID = UUID()
        let tickGate = AppNodeSuspensionGate()
        let head = appNodeHead(projectUUID: projectUUID, snapshotSeq: 2)
        let runtime = AppHydrangeaNodeRuntime(
            durabilityTickGate: tickGate,
            durabilityEmittedHead: head,
            lanSucceeds: true)
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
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

    @Test func stopDrainsOldHeadWorkAndFiltersTransferringSessions() async throws {
        let observeGate = AppNodeSuspensionGate()
        let head = appNodeHead(projectUUID: UUID(), snapshotSeq: 3)
        let runtime = AppHydrangeaNodeRuntime(
            durabilityObserveGate: observeGate,
            durabilityEmittedHead: head,
            lanSucceeds: true)
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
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
        await fixture.store.stopSyncServer()
    }

    // MARK: - Phase 3 lock routing (HYDRANGEA_SDK_DESIGN §10.5)

    /// The wire lock trio, served by the node. `AppStore` no longer implements it at all — the
    /// node's authority is the only answerer and the only holder of the origin binding — the
    /// ledger append lands on the node's durability runtime, and the fail-closed `{ _ in false }`
    /// fence bootstrap the app installed at launch has been overwritten by the authority's own
    /// check — a fenced release that frees its path is only possible once that swap happened.
    @Test func servesTheWireLockTrioFromTheNode() async throws {
        let projectUUID = UUID()
        let head = appNodeHead(projectUUID: projectUUID, snapshotSeq: 7)
        let runtime = AppHydrangeaNodeRuntime(durabilityEmittedHead: head, lanSucceeds: true)
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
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
        // The app never saw the acquire; the node's authority owns the binding now. That the app
        // holds no origin map of its own is a compile-time fact after R8, so the reflection probe
        // that used to assert it here is gone rather than newly unasserted.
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

        #expect(await bridge.hydrangeaLockRelease(
            HydrangeaLockRequest(
                requestID: "node-route-release-all", projectUUID: lockProjectUUID,
                domainRef: "main", sessionID: session.rawValue, paths: nil),
            from: "node-route-owner"))
        #expect(await node.lockSessionIsRemote(session) == false)
        await fixture.store.stopSyncServer()
    }

    /// §3.2's top risk: a SECOND lock table in the process. The node must borrow the app's engine,
    /// so this asserts reference identity against the LIVE dependency literal with no override
    /// installed (A10 — asserting through the fixture override would pin the fixture), and then that
    /// the override path forwards the same instance rather than substituting one.
    @Test func nodeBorrowsTheAppsOneLockEngine() async throws {
        let live = try await AppStoreHydrangeaFixture()
        defer { live.cleanup() }
        #expect(AppStore.hydrangeaNodeServerDependenciesOverride == nil)
        let liveNode = live.store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await liveNode.serverDependencies.lockEngine === live.store.lockManager)

        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }
        let overridden = try await AppStoreHydrangeaFixture()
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
            controlled: true)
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
    /// at the same file both proceed, because `poll(D)`'s per-pass
    /// `reservedBySession` sees ONE holder of record — the supervisor — on the one table the node
    /// arbitrates in. A second engine would put the second worker in a queue behind the first.
    @Test func siblingWorkersShareTheNodesEngine() async throws {
        let runtime = AppHydrangeaNodeRuntime(
            durabilityRemoteLockAuthority: nil, lanSucceeds: true)
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture(
            controlled: true)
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

    /// Invariant 29 (§13.7): a landing-driven release frees its path
    /// within the SAME `poll(D)` pass the release runs — the waiter is resumed by the time
    /// `release(_:paths:requiredHeads:)` returns, with no extra `recheckFences()` in between. This
    /// is what a fence that never resolves (or a node that installs its check but forgets the pump)
    /// would turn into an indefinite park.
    @Test func landingReleaseFreesTheWaiterInTheSamePollPass() async throws {
        let projectUUID = UUID()
        let head = appNodeHead(projectUUID: projectUUID, snapshotSeq: 8)
        let runtime = AppHydrangeaNodeRuntime(durabilityEmittedHead: head, lanSucceeds: true)
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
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

    /// A proxied grant never enters the app's local lock manager. Completion must therefore read
    /// the origin-side claim (and, after restart, the replicated fold) rather than returning early
    /// on local `heldPaths == []` — the Canary regression this suite previously could not express.
    @Test func completedProxiedGrantPublishesAnAcknowledgedRelease() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture(controlled: true)
        defer { fixture.cleanup() }
        await fixture.store.activateConflictArbitration()
        // Authority succession deliberately ignores a ledger writer that is no longer in the
        // reachable roster. Keep this synthetic authority enrolled so the test exercises the
        // proxied route instead of correctly succeeding it and arbitrating locally.
        await runtime.pairedStore.upsert(macDevice(
            "remote-authority", label: "Authority Mac", pairedAt: 1))
        await fixture.store.startSyncServer()
        let peer = try #require(runtime.clientRuntime())
        peer.stageLockOutcome(.granted)
        peer.stageLockReleaseResult(true)

        let project = try #require(await fixture.store.addProject(
            name: "proxied-completion-project", rootPath: fixture.repo.root,
            defaultBranch: "main"))
        let sessionID = try await fixture.store.createSession(
            in: project, title: "proxied", prompt: "")

        #expect(await fixture.store.arbitrate(
            sessionID: sessionID, task: "declare", files: ["never-written.txt"]
        ).resolution == .proceed)
        #expect(await fixture.store.lockManager.heldPaths(sessionID).isEmpty)
        let immediate = await fixture.store.lockQueueSnapshot()
        #expect(immediate.files.map(\.path) == ["never-written.txt"])
        #expect(immediate.files.first?.holders.first?.sessionID == sessionID)

        await fixture.store.releaseCompletedSessionLocks(sessionID)

        #expect(peer.snapshot().lockAcquireCalls == 1)
        #expect(peer.snapshot().lockReleaseCalls == 1)
        await fixture.store.stopSyncServer()
    }

    /// Control is a mesh projection, not an authority-local diagnostic: a holder published by a
    /// different device must appear even though this app's `LockManager` has no corresponding row.
    @Test func controlLockSnapshotIncludesReplicatedRemoteHolder() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture(controlled: true)
        defer { fixture.cleanup() }
        await fixture.store.activateConflictArbitration()
        await fixture.store.startSyncServer()
        let project = try #require(await fixture.store.addProject(
            name: "replicated-lock-project", rootPath: fixture.repo.root,
            defaultBranch: "main"))
        let projectUUID = UUID(uuidString: project.id.rawValue)
            ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue)
        let remoteID = SessionID(rawValue: "remote-lock-holder")
        let fold = HydrangeaLockFold(domains: [
            "main": HydrangeaLockFold.Domain(held: [
                "Sources/Shared.swift": HydrangeaLockFold.Holder(
                    sessionID: remoteID.rawValue, deviceID: "peer-device")
            ])
        ])
        let durability = try #require(runtime.durability())
        durability.stageLockFold(fold, projectUUID: projectUUID)

        let snapshot = await fixture.store.lockQueueSnapshot()

        let file = try #require(snapshot.files.first {
            $0.projectID == project.id && $0.path == "Sources/Shared.swift"
        })
        #expect(file.domainRef == "main")
        #expect(file.holders.map(\.sessionID) == [remoteID])
        #expect(file.holders.map(\.hostID) == ["peer-device"])
        #expect(await fixture.store.lockManager.heldPaths(remoteID).isEmpty)
        await fixture.store.stopSyncServer()
    }

    // MARK: - Phase 5 transcript mirroring (HYDRANGEA_SDK_DESIGN §5.5)

    /// The borrow, pinned by identity on both hops. One `TranscriptMirrorStore` per process: the
    /// app constructs it, the node's server dependencies and its client dependencies both carry
    /// that same actor. A copy anywhere here would mean two mirror drivers over two files.
    @Test func nodeBorrowsTheAppsMirrorStore() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        #expect(AppStore.hydrangeaNodeServerDependenciesOverride == nil)
        let node = fixture.store.hydrangeaNodeForStart(additionalListeners: [])

        let borrowed = try #require(await node.serverDependencies.mirrorStore)
        #expect(borrowed === fixture.store.mirrorStore)
        let clientBorrowed = try #require(
            await node.serverDependencies.clientDependencies.mirrorStore)
        #expect(clientBorrowed === fixture.store.mirrorStore)
        #expect(clientBorrowed === borrowed)

        // A second store would not be the app's, so pin against a different fixture's.
        let other = try await AppStoreHydrangeaFixture()
        defer { other.cleanup() }
        #expect(borrowed !== other.store.mirrorStore)
    }

    /// The exit criterion, as a runtime assertion: the app drives zero transcript tickers and holds
    /// no coordinator, while the node's policy is the one thing ticking over the borrowed store.
    @Test func noAppTickerOrCoordinator() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer()
        let node = try #require(fixture.store.hydrangeaNode)

        #expect(fixture.store.transcriptSyncCoordinator == nil)
        #expect(fixture.store.transcriptSyncTicker == nil)
        let policy = try #require(await node.currentCommittedClient()?.mirrorPolicy)
        #expect(await policy.isTicking)

        // The peer-snapshot fold is the app's other former reconcile edge. Folding one must not
        // resurrect an app-side coordinator.
        await fixture.store.foldHydrangeaPeerSnapshot(
            HydrangeaPeerSnapshot(generationID: 1, sequence: 1, peers: []))
        #expect(fixture.store.transcriptSyncCoordinator == nil)
        #expect(fixture.store.transcriptSyncTicker == nil)

        await fixture.store.stopSyncServer()
    }

    /// Teardown symmetry. The policy is cancelled on the generation stop, the app's client-dependent
    /// slice is already down by the time the node stops the host, and the app's own mirror fields —
    /// which nothing ever populated — stay nil through it, so the stop paths are idempotent rather
    /// than merely unused.
    @Test func mirrorPolicyStopsOnEveryGenerationStop() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer()
        let firstNode = try #require(fixture.store.hydrangeaNode)
        let firstPolicy = try #require(await firstNode.currentCommittedClient()?.mirrorPolicy)
        #expect(await firstPolicy.isTicking)

        await fixture.store.stopSyncServer()
        #expect(await firstPolicy.isTicking == false)
        #expect(fixture.store.transcriptSyncCoordinator == nil)
        #expect(fixture.store.transcriptSyncTicker == nil)
        // Teardown is one ordered sequence: the app's client-dependent slice goes down first, and
        // the node stops the host after it. Ordering is observed at the host factory, so a stop
        // that skipped the app slice — or ran it late — would read `false` here.
        #expect(runtime.clientSliceStoppedBeforeHost() == true)

        // A second stop, and a restart-then-stop, must both land on the same nil state.
        await fixture.store.stopSyncServer()
        #expect(await firstPolicy.isTicking == false)

        await fixture.store.startSyncServer()
        let secondNode = try #require(fixture.store.hydrangeaNode)
        let secondPolicy = try #require(await secondNode.currentCommittedClient()?.mirrorPolicy)
        #expect(await secondPolicy.isTicking)
        await fixture.store.stopSyncServer()
        #expect(await secondPolicy.isTicking == false)
        #expect(fixture.store.transcriptSyncCoordinator == nil)
        #expect(fixture.store.transcriptSyncTicker == nil)
    }

    /// The transfer importer's mesh-mirror fast path follows the store. Normalised at node
    /// construction so both the app's dependency literal and `.live` get the same rule.
    @Test func transferMirrorSourceIsNodeBacked() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let node = fixture.store.hydrangeaNodeForStart(additionalListeners: [])
        let source = try #require(
            await node.serverDependencies.transferMirrorSource
                as? HydrangeaNodeTransferMirrorSource)
        #expect(source.store === fixture.store.mirrorStore)

        // C6.1: the node source keeps the app's contiguous-prefix rule — a mirror short of
        // `throughSeq` is not adopted, one that reaches it is.
        let sessionID = SessionID(rawValue: "phase5-transfer-mirror")
        let header = SessionHeader(
            sessionID: sessionID,
            backend: .claudeCode,
            worktree: fixture.repo.container,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        _ = try await fixture.store.mirrorStore.writeFull(
            sessionID,
            sourceDeviceID: "owner-mac",
            header: header,
            events: phase5MirrorEvents(sessionID, count: 3))
        #expect(await source.completeMirroredTranscript(
            sessionID: sessionID, from: "owner-mac", throughSeq: 4) == nil)
        #expect(await source.completeMirroredTranscript(
            sessionID: sessionID, from: "owner-mac", throughSeq: 3) != nil)
    }

    /// Tier 3 moves, it does not disappear. The app stops answering the mirror tier so the store
    /// is not served twice; the node's bridge answers it from the same borrowed store, and C3.3
    /// still holds — the epoch returned is the mirror header's own.
    @Test func appDoesNotAnswerMirrorTier() async throws {
        let sessionID = SessionID(rawValue: "phase5-mirror-tier")
        let events = phase5MirrorEvents(sessionID, count: 3)

        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        _ = try await fixture.store.mirrorStore.writeFull(
            sessionID,
            sourceDeviceID: "owner-mac",
            header: SessionHeader(
                sessionID: sessionID,
                backend: .claudeCode,
                worktree: fixture.repo.container,
                createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                revertEpoch: 7),
            events: events)
        await fixture.store.startSyncServer()

        // The app holds nothing of its own for this id, and no longer falls through to the mirror.
        #expect(await fixture.store.transcriptEvents(sessionID, afterSeq: 0) == nil)

        // The node's bridge answers the same request from the same store, header epoch intact.
        let bridge = try #require(runtime.serverBridge())
        let served = try #require(await bridge.transcriptEvents(sessionID, afterSeq: 0))
        #expect(served.header?.revertEpoch == 7)
        #expect(served.revertEpoch == 7)
        #expect(served.events.map(\.seq) == [1, 2, 3])
        let incremental = try #require(await bridge.transcriptEvents(sessionID, afterSeq: 2))
        #expect(incremental.header == nil)
        #expect(incremental.events.map(\.seq) == [3])
        await fixture.store.stopSyncServer()
    }

    private func phase5MirrorEvents(_ sessionID: SessionID, count: Int) -> [AgentEvent] {
        (1...count).map { seq in
            AgentEvent(
                sessionID: sessionID,
                seq: UInt64(seq),
                at: Date(timeIntervalSince1970: 1_700_000_000 + Double(seq)),
                backend: .claudeCode,
                nativeType: nil,
                kind: .assistantText(TextChunk(
                    messageID: "m\(seq)", text: "mirror \(seq)", isPartial: false)))
        }
    }

    // MARK: - Archive-time anchor-ref retirement (§7.4)
    //
    // Archiving already stops future capture passes; it never retired what earlier passes left
    // behind. Everything below pins the app half of that wiring: which paths retire, with which
    // repo path, and that archive itself never depends on the retire succeeding.
    //
    // Every assertion below waits on the recording double rather than reading it straight after
    // the call: the retire is now ordered, not awaited, so `setSessionArchived` returning says
    // nothing about whether git has run. `hydrangeaRetireCalls` bounds that wait, and its
    // negative twin `hydrangeaNoRetireBeyond` settles before claiming a retire did *not* happen.

    @Test func archivingRetiresTheSessionAtItsLiveWorktree() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer()
        let durability = try #require(runtime.durability())
        let (sessionID, worktreePath) = try await retirableSession(fixture, title: "archive me")

        await fixture.store.setSessionArchived(sessionID, true)

        #expect(await hydrangeaRetireCalls(durability, count: 1) == [
            .init(sessionID: sessionID.rawValue, repoPath: worktreePath)
        ])
        await fixture.store.stopSyncServer()
    }

    /// A phone or peer Mac archiving lands on `setArchived`, which routes to this device's own
    /// retire — the refs are local to the owner, so there is nothing to fan out.
    @Test func remoteArchiveRetiresIdenticallyAndUnarchiveDoesNot() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer()
        let durability = try #require(runtime.durability())
        let (sessionID, worktreePath) = try await retirableSession(fixture, title: "remote archive")

        try await fixture.store.setArchived(sessionID, true)
        #expect(await hydrangeaRetireCalls(durability, count: 1) == [
            .init(sessionID: sessionID.rawValue, repoPath: worktreePath)
        ])

        // Unarchiving is not a retire — the chat is coming back, and a fresh pass re-anchors.
        try await fixture.store.setArchived(sessionID, false)
        await fixture.store.setSessionArchived(sessionID, false)
        #expect(await hydrangeaNoRetireBeyond(durability, count: 1))
        await fixture.store.stopSyncServer()
    }

    /// The same pair with the wait taken *out*: unarchive issued immediately, before the retire
    /// has been given a chance to be recorded. `remoteArchiveRetiresIdenticallyAndUnarchiveDoesNot`
    /// above waits for the archive's retire to land first, which lets it pass whether or not the
    /// ordered task carries any state — by the time it unarchives, the git work is already done.
    /// Here the task is still queued, and the assertion is that it stands down: an archive the
    /// user immediately undoes must not drop the anchor refs of a chat that is live again.
    ///
    /// Both calls are the local entry point on purpose. `setSessionArchived` bumps
    /// `sessionArchiveGeneration` before its first await, so a second call reaches that bump while
    /// the first call's task is still waiting its turn on the MainActor. The *remote* pair cannot
    /// be the vehicle for this: `setArchived` awaits `ensureController` before it delegates and
    /// `pushSessionSummary` after, and either await hands the queued task its turn — so a remote
    /// archive's retire has typically already run by the time a remote unarchive is even issued.
    /// That path is left to the accepted residue below (`retireHydrangeaAnchorRefs`): the next
    /// capture finds its anchor objects gone and the chain-restart probe re-anchors.
    @Test func immediateUnarchiveCountermandsTheQueuedRetire() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer()
        let durability = try #require(runtime.durability())
        let (sessionID, _) = try await retirableSession(fixture, title: "undo the archive")

        await fixture.store.setSessionArchived(sessionID, true)
        // No `hydrangeaRetireCalls` wait here — that is the whole point of this test.
        await fixture.store.setSessionArchived(sessionID, false)

        #expect(await hydrangeaNoRetireBeyond(durability, count: 0))
        // …and the session really is unarchived, so the "no retire" above is the countermand and
        // not some earlier step having failed to archive it in the first place.
        #expect(fixture.store.summaries.first { $0.id == sessionID }?.archived == false)
        await fixture.store.stopSyncServer()
    }

    /// Archiving a supervisor cascades to its workers; each cascaded archive is a retire of its
    /// own, or every Orchestra worker's anchor refs would outlive the run that made them.
    @Test func supervisorCascadeRetiresEachWorker() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer()
        let durability = try #require(runtime.durability())
        let project = try await retirableProject(fixture)
        let supervisor = try await fixture.store.createSession(
            in: project, title: "supervisor", prompt: "go")
        await fixture.store.awaitOpenSessionSettled()
        let worker = try await fixture.store.createSession(
            in: project, title: "worker", prompt: "go", spawnedBy: supervisor)
        await fixture.store.awaitOpenSessionSettled()

        await fixture.store.setSessionArchived(supervisor, true)

        // Compared as a set: the cascade orders both retires but awaits neither, so which of the
        // two spawned tasks reaches the recorder first is not something the app decides.
        let cascaded = await hydrangeaRetireCalls(durability, count: 2)
        #expect(Set(cascaded.map(\.sessionID))
            == [supervisor.rawValue, worker.rawValue])
        await fixture.store.stopSyncServer()
    }

    /// Delete removes the checkout before it retires, so the path must fall back to the project
    /// root — the anchor refs live in the project repo's shared `refs/nucleic/*` namespace and
    /// survive `git worktree remove`, which is exactly the leak.
    @Test func deleteRetiresAgainstTheProjectRootOnceTheWorktreeIsGone() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer()
        let durability = try #require(runtime.durability())
        let (sessionID, worktreePath) = try await retirableSession(fixture, title: "delete me")

        await fixture.store.deleteSession(sessionID)

        #expect(!FileManager.default.fileExists(atPath: worktreePath))
        #expect(await hydrangeaRetireCalls(durability, count: 1) == [
            .init(sessionID: sessionID.rawValue, repoPath: fixture.repo.root)
        ])
        await fixture.store.stopSyncServer()
    }

    /// Deleting the whole project cascades over its chats without routing through
    /// `deleteSession`, so it carries its own retire — and it must aim at the project root for
    /// the same reason the single delete does. It used to resolve each session's worktree path
    /// *before* discarding that worktree and then hand the retire the dead directory, so every
    /// ref it existed to drop outlived the project. Both chats here are covered, including the
    /// one whose checkout is already gone.
    @Test func deletingAProjectRetiresEveryChatAgainstTheProjectRoot() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer()
        let durability = try #require(runtime.durability())
        let project = try await retirableProject(fixture)
        let first = try await fixture.store.createSession(
            in: project, title: "kept", prompt: "go")
        await fixture.store.awaitOpenSessionSettled()
        let second = try await fixture.store.createSession(
            in: project, title: "also kept", prompt: "go")
        await fixture.store.awaitOpenSessionSettled()

        await fixture.store.deleteProject(project.id)

        let retires = await hydrangeaRetireCalls(durability, count: 2)
        #expect(Set(retires.map(\.sessionID)) == [first.rawValue, second.rawValue])
        // The load-bearing half: not one of them names a path that `discard` just removed.
        #expect(retires.allSatisfy { $0.repoPath == fixture.repo.root })
        await fixture.store.stopSyncServer()
    }

    /// Best-effort by construction: with no node running there is nothing to retire against, and
    /// the archive must still complete rather than fail or hang on the missing seam.
    @Test func archiveSucceedsWhenThereIsNoNodeToRetireThrough() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        #expect(fixture.store.hydrangeaNode == nil)
        let (sessionID, _) = try await retirableSession(fixture, title: "no node")

        await fixture.store.setSessionArchived(sessionID, true)

        #expect(fixture.store.summaries.first { $0.id == sessionID }?.archived == true)
    }

    /// The catch-up that makes skipping safe: the sweep retires every archived chat it walks,
    /// including the ones whose worktree AND branch are already gone — precisely the population
    /// an earlier skipped retire would otherwise have leaked forever.
    @Test func archivedWorktreeSweepRetriesTheRetire() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer()
        let durability = try #require(runtime.durability())
        let (sessionID, _) = try await retirableSession(fixture, title: "swept")
        await fixture.store.markSessionDone(sessionID)
        await fixture.store.setSessionArchived(sessionID, true)
        #expect(await hydrangeaRetireCalls(durability, count: 1).count == 1)

        // The fixture's clock is fixed, so `archivedAt == now()`; without a zero interval the
        // sweep's `archivedAt <= cutoff` is false and it would skip the session entirely.
        fixture.store.archivedWorktreeCleanupInterval = 0
        await fixture.store.sweepArchivedWorktrees()

        let swept = await hydrangeaRetireCalls(durability, count: 2)
        #expect(swept.count == 2)
        #expect(swept.allSatisfy { $0.sessionID == sessionID.rawValue })
        await fixture.store.stopSyncServer()
    }

    /// The catch-up has to be wider than the reclaim it rides along with. Branch and worktree
    /// removal are only safe once a chat is finished or moved away; the anchor refs of an
    /// *unfinished* archived chat are just as dead, and gating their retire on completion leaks
    /// them permanently — nothing ever revisits an archived chat that never completed. So the
    /// retire step is deliberately ungated on `isCompleted`/`movedToDeviceID`, and this session,
    /// which the reclaim below it skips, must still be retired.
    @Test func sweepRetiresAnUnfinishedArchivedChatThenNeverRepeatsIt() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer()
        let durability = try #require(runtime.durability())
        // No `markSessionDone`: this chat is archived while still unfinished, so the reclaim
        // guard's `isCompleted || movedToDeviceID != nil` is false for it.
        let (sessionID, worktreePath) = try await retirableSession(fixture, title: "unfinished")
        await fixture.store.setSessionArchived(sessionID, true)
        #expect(await hydrangeaRetireCalls(durability, count: 1).count == 1)

        fixture.store.archivedWorktreeCleanupInterval = 0
        await fixture.store.sweepArchivedWorktrees()

        let swept = await hydrangeaRetireCalls(durability, count: 2)
        #expect(swept.count == 2)
        #expect(swept.allSatisfy { $0.sessionID == sessionID.rawValue })
        // The reclaim really did skip it — the retire is the only thing that ran.
        #expect(FileManager.default.fileExists(atPath: worktreePath))

        // And it retires exactly once per launch: without the in-memory guard this sweep runs
        // on a timer and would spawn a fresh pair of git processes for every archived chat,
        // every pass, forever. Natural retry is the next launch.
        await fixture.store.sweepArchivedWorktrees()
        await fixture.store.sweepArchivedWorktrees()
        #expect(await hydrangeaNoRetireBeyond(durability, count: 2))
        await fixture.store.stopSyncServer()
    }

    // MARK: Shared fixtures

    private func retirableProject(_ fixture: AppStoreHydrangeaFixture) async throws -> Project {
        try #require(await fixture.store.addProject(
            name: "retire", rootPath: fixture.repo.root, defaultBranch: "main"))
    }

    /// A real session with a real checkout — the retire path reads `worktreePath` off the
    /// persisted record and probes the filesystem, so a synthesized summary would not exercise it.
    private func retirableSession(
        _ fixture: AppStoreHydrangeaFixture, title: String
    ) async throws -> (SessionID, String) {
        let project = try await retirableProject(fixture)
        let sessionID = try await fixture.store.createSession(
            in: project, title: title, prompt: "go")
        fixture.store.openSessionID = sessionID
        await fixture.store.awaitOpenSessionSettled()
        let path = try #require(
            await fixture.store.sessions(for: project.id)
                .first { $0.id == sessionID }?.worktreePath)
        #expect(FileManager.default.fileExists(atPath: path))
        return (sessionID, path)
    }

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

    /// A connected peer that passes the two-part unified-projection readiness gate (§10.7).
    ///
    /// Readiness used to be an AppStore-only prefilter, so a peer built by hand here still reached
    /// the dispatch engine. Slice 3 moves `projectionHostIsReady` into the node's candidate
    /// snapshot (`HydrangeaPlacementFacts.readyHostIDs`), where the scorer rejects an unready host
    /// in *every* tier — preview and engine now agree, and both fail closed. Minting through the
    /// shared readiness fixture is what keeps these node-lifecycle cases about the node.
    private func peerPresence(
        _ deviceID: String,
        label: String,
        transport: SyncTransportHint? = nil,
        canReceiveSessionTransfer: Bool = false
    ) -> PeerClient.PeerPresence {
        MeshReadinessFixture.readyPeer(
            deviceID,
            label: label,
            transport: transport,
            canReceiveSessionTransfer: canReceiveSessionTransfer,
            canAcknowledgeDispatch: true)
    }

    /// The same peer with both readiness halves withheld — no `canServeUnifiedProjection`, no
    /// `com.nucleic.projection` facet — which is exactly how a Mac running a build that predates
    /// the gate presents itself.
    private func unreadyPeerPresence(
        _ deviceID: String,
        label: String
    ) -> PeerClient.PeerPresence {
        PeerClient.PeerPresence(
            deviceID: deviceID,
            label: label,
            kind: .mac,
            connected: true,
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

    // MARK: - The detached server-commit fold

    /// `startSyncServer` starts the node with `startDetachingServerCommitFollowUp()`, so the
    /// node's `start()` may return before the app has folded the server lease. Everything the
    /// tail of `startSyncServer` reads (`syncHost`, `syncHostID`, `syncPairedStore`) must be there
    /// when it returns: it waits on the follow-up as its own `followUp` lap.
    @Test func startSyncServerReturnsWithTheServerLeaseFolded() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        await fixture.store.startSyncServer()

        let node = try #require(fixture.store.hydrangeaNode, nodeDiagnostics(fixture, runtime))
        // Nothing is outstanding: the follow-up the launch start left running has finished.
        await node.awaitServerCommitFollowUp()
        #expect(fixture.store.syncHost != nil)
        #expect(fixture.store.syncHostID != nil)
        #expect(fixture.store.syncPairedStore != nil)
        #expect(fixture.store.syncRunning)
        await fixture.store.stopSyncServer()
    }

    /// The presence seed is a static read over the cast store the port captured, so it neither
    /// needs the main actor nor an `AppStore`; a store that doesn't persist casts seeds nothing.
    @Test func presenceSeedWithoutACastStoreIsEmpty() async {
        let seed = await AppStore.nodeRunnerPresenceSnapshot(castStore: nil)
        #expect(seed.isEmpty)
    }

    @Test func presenceSeedReadsTheDurableCardsFromTheCapturedStore() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let peerID = "peer-runner"
        let runner = RunnerPresence(
            hostName: "Runner", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, backends: [], projects: [], canCreateProjects: true,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        _ = try await fixture.database.ingestCasts([WireCast(
            originHostID: peerID,
            channel: MeshCastChannel.runnerPresence,
            castSeq: 1,
            mode: .state,
            key: peerID,
            typeID: RunnerPresence.typeID,
            payload: try #require(runner.encodedCastPayload()),
            sentAt: Date(timeIntervalSince1970: 1_700_000_000))])

        // Another channel's card for the same host must not reach the seed: the read is the
        // runner-presence channel's rows only.
        _ = try await fixture.database.ingestCasts([WireCast(
            originHostID: peerID,
            channel: "activity",
            castSeq: 1,
            mode: .stream,
            key: peerID,
            typeID: "t.v1",
            payload: Data([1]),
            sentAt: Date(timeIntervalSince1970: 1_700_000_000))])

        // The store the port captures at construction, read without an `AppStore` in sight.
        let seed = await AppStore.nodeRunnerPresenceSnapshot(
            castStore: fixture.store.database as? any CastPersisting)
        #expect(seed[peerID]?.hostName == "Runner")
        #expect(seed.count == 1)
    }

    /// Attached to the `#require`/`#expect`s that read what the node built from the probe's fake
    /// dependencies. When one comes back empty the message separates the two explanations:
    /// - H1, the binding or override was lost: `isBound`, `overridePresent` or `installedIsThisProbe`
    ///   is false, so the node was built from the live dependencies and `durabilityFactoryCount`
    ///   and `clientRuntimes` stay 0 without any error.
    /// - H2, `startSyncServer` returned early: the three are true, yet `hydrangeaNode` is nil or
    ///   `lastError` names the step that failed.
    private func nodeDiagnostics(
        _ fixture: AppStoreHydrangeaFixture,
        _ runtime: AppHydrangeaNodeRuntime
    ) -> Comment {
        let store = fixture.store
        return Comment(rawValue: """
            node diagnostics: lastError=\(store.lastError ?? "nil"), \
            isBound=\(runtime.isBound(store)), \
            overridePresent=\(AppStore.hydrangeaNodeServerDependenciesOverride != nil), \
            installedIsThisProbe=\(AppHydrangeaNodeRuntime.installedProbe === runtime), \
            hydrangeaNodeBuilt=\(store.hydrangeaNode != nil), \
            durabilityFactoryCount=\(runtime.durabilityFactoryCount()), \
            clientRuntimeCount=\(runtime.clientRuntimeCount()). \
            H1 (binding/override lost) if isBound, overridePresent or installedIsThisProbe is \
            false; H2 (startSyncServer returned early) if all three are true and lastError is set \
            or hydrangeaNodeBuilt is false.
            """)
    }

    // MARK: Store-root claim (node tenancy plan §3.11, wave T0)

    private final class StoreRootLogLines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func append(_ line: String) { lock.withLock { stored.append(line) } }
        var lines: [String] { lock.withLock { stored } }
    }

    /// A store root another process holds keeps the node off, names the holder on the off state,
    /// and the next attempt after the holder exits starts it.
    @Test func storeRootHeldByAnotherProcessKeepsTheNodeOffUntilItIsReleased() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        runtime.installOverride()
        let log = StoreRootLogLines()
        AppStore.hydrangeaStoreRootClaimOverride = true
        // Long: this test restarts by hand, and the retry task must not race it.
        AppStore.hydrangeaStoreRootRetryInterval = .seconds(3600)
        AppStore.meshLifecycleLogSink = { _, message in log.append(message) }
        defer {
            AppStore.hydrangeaNodeServerDependenciesOverride = nil
            AppStore.hydrangeaStoreRootClaimOverride = nil
            AppStore.hydrangeaStoreRootRetryInterval = .seconds(30)
            AppStore.meshLifecycleLogSink = nil
        }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let root = store.hydrangeaDurabilityStoreRoot
        // Stands in for a `hydrangead` (another open file description, as another process has).
        let other = try HydrangeaStoreRootLock.acquire(
            storeRoot: root,
            holder: HydrangeaStoreRootHolder(pid: 4242, program: "hydrangead", version: "1.2.3"))
        defer {
            other.release()
            store.releaseHydrangeaStoreRootClaim()
        }

        await store.startSyncServer()

        let off = try #require(store.hydrangeaMeshOffState)
        #expect(off.kind == .startFailed)
        #expect(off.reason.contains("Hydrangea store in use by hydrangead (pid 4242) since "))
        #expect(off.reason.hasSuffix("the mesh is off until it exits"))
        #expect(off.summary.hasPrefix("Remote access couldn't start: Hydrangea store in use by"))
        #expect(store.lastError == off.reason)
        #expect(store.syncRunning == false)
        #expect(log.lines.contains("mesh: store root held by hydrangead pid=4242; node not started"))
        #expect(store.syncHost == nil)
        #expect(HydrangeaStoreRootLock.processClaim(storeRoot: root) == nil)

        // The holder exits: the next start takes the root and clears the refusal.
        other.release()
        await store.startSyncServer()
        #expect(store.hydrangeaMeshOffState == nil)
        #expect(store.lastError == nil)
        #expect(store.syncRunning)
        let claim = try #require(HydrangeaStoreRootLock.processClaim(storeRoot: root))
        #expect(claim.holder.pid == getpid())
        #expect(claim.holder.program == "Nucleic")

        await store.stopSyncServer()
    }

    /// A refused claim retries on its own and starts the node when the holder lets go.
    @Test func refusedStoreRootClaimRetriesAndStartsTheNodeWhenReleased() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        runtime.installOverride()
        AppStore.hydrangeaStoreRootClaimOverride = true
        AppStore.hydrangeaStoreRootRetryInterval = .milliseconds(50)
        defer {
            AppStore.hydrangeaNodeServerDependenciesOverride = nil
            AppStore.hydrangeaStoreRootClaimOverride = nil
            AppStore.hydrangeaStoreRootRetryInterval = .seconds(30)
        }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let other = try HydrangeaStoreRootLock.acquire(
            storeRoot: store.hydrangeaDurabilityStoreRoot,
            holder: HydrangeaStoreRootHolder(pid: 4243, program: "hydrangead", version: "1.2.3"))
        defer {
            other.release()
            store.releaseHydrangeaStoreRootClaim()
        }

        await store.startSyncServer()
        #expect(store.hydrangeaMeshOffState?.kind == .startFailed)
        #expect(store.syncRunning == false)

        other.release()
        #expect(await hydrangeaEventually { await MainActor.run { store.syncRunning } })
        #expect(store.hydrangeaMeshOffState == nil)

        await store.stopSyncServer()
    }

    /// Without the seam a test store takes no claim, so `swift test` never contends with a
    /// running Nucleic and a held root changes nothing.
    @Test func storeRootClaimIsOffUnderTestsByDefault() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        #expect(store.hydrangeaStoreRootClaimEnabled == false)
        let other = try HydrangeaStoreRootLock.acquire(
            storeRoot: store.hydrangeaDurabilityStoreRoot,
            holder: HydrangeaStoreRootHolder(pid: 4244, program: "hydrangead", version: "1.2.3"))
        defer { other.release() }

        await store.startSyncServer()
        #expect(store.hydrangeaMeshOffState == nil)
        #expect(store.syncRunning)
        await store.stopSyncServer()
    }
}
