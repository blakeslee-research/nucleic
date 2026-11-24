import Foundation
import HydrangeaProjectionStore
import NucleicProjection
import HydrangeaProtocol
import Testing
import HydrangeaMesh
import HydrangeaTransfer
import HydrangeaTestSupport

@testable import HydrangeaNode
@testable import NucleicCore

/// Phase 3's integration gate (HYDRANGEA_SDK_DESIGN §10.13–10.14): two real AppStores, each
/// running the production Hydrangea owner/viewer bridges, joined over an in-memory loopback.
/// Unit suites pin the folds individually; this suite pins that the DTOs and actions actually
/// survive every layer between the two stores.
@MainActor
@Suite(
    "Unified projection end to end", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride, .hostGitTestTrust)
struct UnifiedProjectionEndToEndTests {
    @Test("Two-store loopback projects, acts, disconnects, and reconnects symmetrically")
    func twoStoreLoopback() async throws {
        try await withFixture { fixture in
            let owner = fixture.owner
            let viewer = fixture.viewer
            let ownerHostID = fixture.ownerEndpoint.identity.hostID
            let viewerHostID = fixture.viewerEndpoint.identity.hostID

            // Give B a peer chat to look at while it resolves its own worker's approval. This is
            // created by A's ordinary path and mirrored over the same live connection as the rest.
            let viewerProject = try #require(await viewer.addProject(
                name: "viewer-project", rootPath: fixture.viewerRepo.root,
                defaultBranch: "main"))
            let viewerSession = try await viewer.createSession(
                in: viewerProject, title: "A's peer chat", prompt: "finish")
            try await requireEventually("A's local row and B's mirror never arrived") {
                await MainActor.run {
                    viewer.projectionRows.contains {
                        $0.hostID == viewerHostID && $0.sessionID == viewerSession
                    } && owner.meshPeers.first { $0.deviceID == viewerHostID }?.sessions.contains {
                        $0.sessionID == viewerSession
                    } == true
                }
            }

            let project = try #require(await owner.addProject(
                name: "owner-project", rootPath: fixture.ownerRepo.root,
                defaultBranch: "main"))
            let supervisor = try await owner.createSession(
                in: project, title: "Orchestra supervisor", prompt: "delegate",
                effort: OrchestrationMode.effortSentinel)
            try await requireEventually("the supervisor never entered its held-open turn") {
                await MainActor.run {
                    owner.summaries.first { $0.id == supervisor }?.status == .running
                }
            }
            let parent = try #require(await owner.liveSnapshot(supervisor)?.session)

            // Use the real spawn path. The first worker owns the only concurrency slot and raises
            // an approval; the second is therefore queued by prepareOrchestraWorker itself.
            let approvalSpawn = await owner.spawnOrchestraWorker(
                OrchestraWorkerRequest(
                    task: "approval worker", prompt: "raise a write approval"),
                parent: parent, project: project)
            let approvalWorker = try spawnedWorkerID(approvalSpawn)
            try await requireEventually("the first worker never raised its approval") {
                await fixture.approvalProbe.request() != nil
            }

            let queuedSpawn = await owner.spawnOrchestraWorker(
                OrchestraWorkerRequest(task: "queued worker", prompt: "wait for the slot"),
                parent: parent, project: project)
            let queuedWorker = try spawnedWorkerID(queuedSpawn)
            let workerIDs: Set<SessionID> = [approvalWorker, queuedWorker]

            try await requireEventually("the two-store worker projection did not converge") {
                await MainActor.run {
                    let ownerWorkers = owner.projectionWorkerRows(for: supervisor)
                    let viewerWorkers = viewer.projectionWorkerRows(
                        for: supervisor, on: ownerHostID)
                    let ownerProgress = owner.projection.workerTrees[
                        NucleicProjectionSessionKey(
                            hostID: ownerHostID, sessionID: supervisor)]?.currentWaveProgress
                    let viewerProgress = viewer.projection.workerTrees[
                        NucleicProjectionSessionKey(
                            hostID: ownerHostID, sessionID: supervisor)]?.currentWaveProgress
                    return Set(ownerWorkers.map(\.sessionID)) == workerIDs
                        && Set(viewerWorkers.map(\.sessionID)) == workerIDs
                        && ownerProgress?.running == 1 && ownerProgress?.queued == 1
                        && viewerProgress?.running == 1 && viewerProgress?.queued == 1
                }
            }

            let remoteProject = ProjectSummary(
                id: project.id, name: project.name,
                isNucleicControlled: project.isNucleicControlled,
                nvrsionActive: project.nvrsionActive,
                sandboxed: project.sandbox?.enabled == true,
                defaultBranch: project.defaultBranch.value,
                hostID: ownerHostID, hostLabel: "Owner Mac")

            // Symptom 1: worker rows exist in the projection but never leak into sidebar/Recents.
            let ownerSidebar = owner.summaries(for: project.id)
            let viewerSidebar = viewer.summaries(for: remoteProject)
            #expect(ownerSidebar.map(\.id) == [supervisor])
            #expect(viewerSidebar.map(\.id) == [supervisor])
            #expect(owner.recentSummaries(limit: 50).contains { workerIDs.contains($0.id) } == false)
            #expect(viewer.recentSummaries(limit: 50).contains { workerIDs.contains($0.id) } == false)
            #expect(owner.recentSummaries(limit: 50).contains { $0.id == supervisor })
            #expect(viewer.recentSummaries(limit: 50).contains { $0.id == supervisor })

            // The rows on A are the rows B looped back into its own store. Equality covers every
            // shared field (lineage, queue state, facets and timestamps included); both legitimately
            // carry B's origin id because origin is part of the projection key, not viewer state.
            let ownerRows = owner.projectionRows
                .filter { $0.hostID == ownerHostID && $0.projectID == project.id }
                .sorted { $0.sessionID.rawValue < $1.sessionID.rawValue }
            let viewerRows = viewer.projectionRows
                .filter { $0.hostID == ownerHostID && $0.projectID == project.id }
                .sorted { $0.sessionID.rawValue < $1.sessionID.rawValue }
            #expect(viewerRows == ownerRows)

            // Symptom 2: opening the supervisor on either Mac folds the identical tree and wave.
            let supervisorWire = try #require(
                viewer.meshPeers.first { $0.deviceID == ownerHostID }?.sessions.first {
                    $0.sessionID == supervisor
                })
            viewer.openRemoteSession(supervisorWire, on: ownerHostID)
            owner.openSessionID = supervisor
            try await requireEventually("the open supervisor projections did not converge") {
                await MainActor.run {
                    guard let remote = viewer.openProjection, let local = owner.openProjection else {
                        return false
                    }
                    return Set(remote.workerTree.workers.map(\.row.sessionID)) == workerIDs
                        && Set(local.workerTree.workers.map(\.row.sessionID)) == workerIDs
                        && remote.workerTree.currentWaveProgress.workingAndWaiting == (1, 1)
                        && local.workerTree.currentWaveProgress.workingAndWaiting == (1, 1)
                        && !remote.presentedApprovals.isEmpty
                }
            }
            let remoteOpen = try #require(viewer.openProjection)
            let localOpen = try #require(owner.openProjection)
            #expect(remoteOpen.workerTree.currentWaveProgress
                == localOpen.workerTree.currentWaveProgress)

            // A peer missing either half of readiness contributes exactly one update row and no
            // payload, and cannot be offered as a transfer destination.
            let livePeers = viewer.meshPeers
            let oldPeer = PeerClient.PeerPresence(
                deviceID: "old-mac", label: "Old Mac", kind: .mac, connected: true,
                transport: .lan,
                sessions: [WireSessionSummary(
                    sessionID: SessionID(rawValue: "old-chat"), projectID: "old-project",
                    projectName: "Old Project", backend: .claudeCode, status: .running,
                    title: "must not render", branch: "main", lastSeq: 0, diffStat: nil,
                    updatedAt: fixture.now())],
                appFacets: NucleicFacetCodec.setting(
                    NucleicPeerFacet(), namespace: NucleicFacetNamespace.projection),
                canReceiveSessionTransfer: true,
                canServeUnifiedProjection: false)
            viewer.setMeshPeersForTesting(livePeers + [oldPeer])
            await viewer.projectionFoldPeers(livePeers + [oldPeer])
            try await requireEventually("the hard-blocked peer did not publish its update row") {
                await MainActor.run {
                    viewer.projectionUpdateRequired.count == 1
                        && viewer.projectionUpdateRequired.first?.hostID == "old-mac"
                }
            }
            let update = try #require(viewer.projectionUpdateRequired.first)
            #expect(update.hostLabel == "Old Mac")
            #expect(update.reason == .missingGenericCapability)
            #expect(!viewer.projectionRows.contains { $0.hostID == "old-mac" })
            #expect(!viewer.projection.projects.contains { $0.hostID == "old-mac" })
            #expect(!viewer.transferDestinations().contains { $0.deviceID == "old-mac" })
            viewer.setMeshPeersForTesting(livePeers)
            await viewer.projectionFoldPeers(livePeers)

            // Exercise resolveOwnedApproval while B is looking at A. The remote responder ignores
            // the caller's display string and is stamped from A's authenticated paired identity.
            let viewerWire = try #require(
                owner.meshPeers.first { $0.deviceID == viewerHostID }?.sessions.first {
                    $0.sessionID == viewerSession
                })
            owner.openRemoteSession(viewerWire, on: viewerHostID)
            try await requireEventually("B did not open A's different peer chat") {
                await MainActor.run {
                    owner.openHostID == viewerHostID && owner.openSessionID == viewerSession
                }
            }

            let presented = try #require(
                viewer.openProjection?.presentedApprovals.first {
                    $0.approval.sessionID == approvalWorker
                })
            #expect(presented.fromWorker)
            #expect(presented.worker?.sessionID == approvalWorker)
            #expect(presented.worker?.title
                == owner.summaries.first { $0.id == approvalWorker }?.title)
            let approvalID = presented.approval.id
            let response = await viewer.ownerRouter.respondToApproval(
                approvalID, .allow(), on: ownerHostID, by: "untrusted viewer string")
            #expect(response == .sent(hostID: ownerHostID))
            try await requireEventually("B's worker controller never consumed A's decision") {
                await fixture.approvalProbe.resolution() != nil
            }
            let resolved = try #require(await fixture.approvalProbe.resolution())
            #expect(resolved.id == approvalID)
            #expect(resolved.decision == .allow())
            #expect(resolved.decidedBy == ResponderLabel.compose(
                name: "Viewer Mac", fingerprint: String(viewerHostID.prefix(16))))
            #expect(owner.openHostID == viewerHostID)
            #expect(owner.openSessionID == viewerSession)

            // Both destination shapes ride A→B and return request-correlated accepted/terminal
            // events. The same shapes routed by B to B run through the in-process dispatcher.
            let remoteSessionKey = NucleicProjectionSessionKey(
                hostID: ownerHostID, sessionID: supervisor)
            let remoteProjectKey = NucleicProjectionProjectKey(
                hostID: ownerHostID, projectID: project.id)
            let remoteNoteID = "remote-note"
            let remoteNoteOutcome = await viewer.ownerRouter.route(
                .note(session: remoteSessionKey, text: "note from A", icon: "network"),
                requestID: remoteNoteID)
            if case .app(let hostID, .completed(message: _, artifact: _)) = remoteNoteOutcome {
                #expect(hostID == ownerHostID)
            } else {
                Issue.record("remote note did not reach an accepted terminal event: \(remoteNoteOutcome)")
            }
            try await requireEventually("A never received both correlated note events") {
                await MainActor.run {
                    viewer.ownerRouter.events(from: ownerHostID, correlating: remoteNoteID)
                        .hasAcceptedAndTerminal
                }
            }
            try await requireEventually("the remotely routed note did not land on B") {
                await owner.liveTranscript(supervisor).contains {
                    if case .note(let note) = $0.kind { return note.text == "note from A" }
                    return false
                }
            }

            let remoteBuildID = "remote-build"
            let remoteBuildOutcome = await viewer.ownerRouter.route(
                .buildRun(project: remoteProjectKey, kind: .build),
                requestID: remoteBuildID)
            if case .app(let hostID, .completed(message: _, artifact: _)) = remoteBuildOutcome {
                #expect(hostID == ownerHostID)
            } else {
                Issue.record("remote build did not reach an accepted terminal event: \(remoteBuildOutcome)")
            }
            try await requireEventually("A never received both correlated build events") {
                await MainActor.run {
                    viewer.ownerRouter.events(from: ownerHostID, correlating: remoteBuildID)
                        .hasAcceptedAndTerminal
                }
            }
            try await requireEventually("A's project command did not run on B") {
                fixture.ownerRepo.buildInvocationCount >= 1
            }

            let localSessionKey = NucleicProjectionSessionKey(
                hostID: ownerHostID, sessionID: supervisor)
            let localNoteOutcome = await owner.ownerRouter.route(
                .note(session: localSessionKey, text: "note from B", icon: nil),
                requestID: "local-note")
            if case .app(let hostID, .completed(message: _, artifact: _)) = localNoteOutcome {
                #expect(hostID == ownerHostID)
            } else {
                Issue.record("local note did not reach an accepted terminal event: \(localNoteOutcome)")
            }
            try await requireEventually("B's local route did not run in process") {
                await owner.liveTranscript(supervisor).contains {
                    if case .note(let note) = $0.kind { return note.text == "note from B" }
                    return false
                }
            }
            let localBuildOutcome = await owner.ownerRouter.route(
                .buildRun(project: remoteProjectKey, kind: .build),
                requestID: "local-build")
            if case .app(let hostID, .completed(message: _, artifact: _)) = localBuildOutcome {
                #expect(hostID == ownerHostID)
            } else {
                Issue.record("local build did not reach an accepted terminal event: \(localBuildOutcome)")
            }
            try await requireEventually("B's local project route did not run in process") {
                fixture.ownerRepo.buildInvocationCount >= 2
            }

            // A transport loss clears B's rows but not A's own. Reconnect restores them. The stale
            // token write is deliberate: acceptance requires reconnect to mint a new generation,
            // so the old generation must be unable to resurrect a row afterward.
            let oldConnection = try #require(
                await viewer.projectionStore.currentConnection(for: ownerHostID))
            fixture.viewerEndpoint.dialer.disconnectAndBlock()
            // The viewer holds a dropped host's rows, marked stale, through the 15 s wall-clock
            // reconnect grace (`SidebarMeshStatus.reconnectGrace`, stamped in
            // `meshPeerMissingSince` when `meshPeers` flips) and only then retires them — via a
            // `Task.sleep` that needs a main-actor turn. That made this wait cost the grace plus
            // main-actor starvation, and the slot was held throughout. The grace has a single
            // clock, `meshPeerMissingSince`, so once the drop is observed lapse it by backdating
            // that stamp and running the same expiry pass the timer runs. The assertion below is
            // unchanged: the lapsed host's rows are gone and the viewer's own survive.
            try await requireEventually("B never observed A's transport drop") {
                await MainActor.run {
                    viewer.meshPeers.first { $0.deviceID == ownerHostID }?.connected == false
                }
            }
            try await requireEventually("B's disconnected rows stayed visible on A") {
                await MainActor.run {
                    viewer.meshPeerMissingSince[ownerHostID] = Date().addingTimeInterval(
                        -SidebarMeshStatus.reconnectGrace - 1)
                }
                await viewer.projectionExpireStalePeers()
                return await MainActor.run {
                    !viewer.projectionRows.contains { $0.hostID == ownerHostID }
                        && viewer.projectionRows.contains {
                            $0.hostID == viewerHostID && $0.sessionID == viewerSession
                        }
                }
            }
            fixture.viewerEndpoint.dialer.reconnect()
            try await requireEventually("B's rows did not return after reconnect") {
                await MainActor.run {
                    Set(viewer.projectionRows.filter { $0.hostID == ownerHostID }
                        .map(\.sessionID)).isSuperset(of: [supervisor, approvalWorker, queuedWorker])
                }
            }
            let newConnection = try #require(
                await viewer.projectionStore.currentConnection(for: ownerHostID))
            #expect(newConnection != oldConnection, "reconnect must advance the projection generation")

            let staleSession = WireSessionSummary(
                sessionID: SessionID(rawValue: "stale-generation-row"),
                projectID: project.id.rawValue, projectName: project.name,
                backend: .claudeCode, status: .running, title: "must be rejected",
                branch: "main", lastSeq: 0, diffStat: nil, updatedAt: fixture.now())
            await viewer.projectionStore.upsertSession(
                staleSession, for: ownerHostID, connection: oldConnection)
            try? await Task.sleep(for: .milliseconds(50))
            #expect(!viewer.projectionRows.contains {
                $0.hostID == ownerHostID && $0.sessionID == staleSession.sessionID
            }, "a retired generation must not resurrect a stale row")
        }
    }

    /// A second connection without the projection bit proves the downgrade is negotiated per
    /// connection: a current Mac still sees `.queued` while a legacy viewer sees `.running`.
    @Test("Queued status is down-converted only for a legacy connection")
    func queuedStatusCompatibility() async throws {
        let queuedID = SessionID(rawValue: "queued")
        let queued = WireSessionSummary(
            sessionID: queuedID, projectID: "p1", projectName: "Project",
            backend: .claudeCode, status: .queued, title: "queued worker",
            branch: "main", lastSeq: 0, diffStat: nil,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let running = WireSessionSummary(
            sessionID: queuedID, projectID: "p1", projectName: "Project",
            backend: .claudeCode, status: .running, title: "queued worker",
            branch: "main", lastSeq: 0, diffStat: nil,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [],
                canServeUnifiedProjection: true),
            sessions: [queued])
        let host = SyncHost(identity: DeviceIdentity(), bridge: bridge)
        let listener = ManualListener()
        try await host.start(listener: listener)

        let (legacyChannel, legacyServer) = MemoryChannel.pair()
        listener.push(legacyServer)
        let legacyPairing = await host.beginPairing()
        let legacy = SyncClient(
            channel: legacyChannel, identity: DeviceIdentity(),
            hostStaticKey: legacyPairing.hostStaticKey,
            mode: .pair(secret: legacyPairing.pairingSecret),
            deviceID: "legacy", deviceLabel: "Legacy",
            clientCaps: WireClientCapabilities(canServeUnifiedProjection: false))
        let legacyEvents = EventRecorder()
        await legacyEvents.consume(legacy.start())

        // A pairing secret is a one-window capability. Wait for the first handshake to consume
        // it before beginPairing() mints the capable client's secret and replaces the window.
        let legacyReady = await hydrangeaEventually(timeout: .seconds(20)) {
            await legacyEvents.hasBuffered { if case .ready = $0 { true } else { false } }
        }
        #expect(legacyReady)
        guard legacyReady else { await host.stop(); return }
        _ = await legacyEvents.waitFor { if case .ready = $0 { true } else { false } }

        let (capableChannel, capableServer) = MemoryChannel.pair()
        listener.push(capableServer)
        let capablePairing = await host.beginPairing()
        let capable = SyncClient(
            channel: capableChannel, identity: DeviceIdentity(),
            hostStaticKey: capablePairing.hostStaticKey,
            mode: .pair(secret: capablePairing.pairingSecret),
            deviceID: "capable", deviceLabel: "Capable",
            clientCaps: WireClientCapabilities(canServeUnifiedProjection: true))
        let capableEvents = EventRecorder()
        await capableEvents.consume(capable.start())

        let capableReady = await hydrangeaEventually(timeout: .seconds(20)) {
            await capableEvents.hasBuffered { if case .ready = $0 { true } else { false } }
        }
        #expect(capableReady)
        guard capableReady else { await host.stop(); return }
        _ = await capableEvents.waitFor { if case .ready = $0 { true } else { false } }

        await legacy.send(.listSessions)
        await capable.send(.listSessions)
        let bothListed = await hydrangeaEventually(timeout: .seconds(20)) {
            let legacyListed = await legacyEvents.hasBuffered {
                if case .sessionList = $0 { true } else { false }
            }
            let capableListed = await capableEvents.hasBuffered {
                if case .sessionList = $0 { true } else { false }
            }
            return legacyListed && capableListed
        }
        #expect(bothListed)
        guard bothListed else { await host.stop(); return }
        let legacyList = await legacyEvents.waitFor {
            if case .sessionList = $0 { true } else { false }
        }
        let capableList = await capableEvents.waitFor {
            if case .sessionList = $0 { true } else { false }
        }
        if case .sessionList(let rows) = legacyList { #expect(rows == [running]) }
        else { Issue.record("legacy connection did not receive a session list") }
        if case .sessionList(let rows) = capableList { #expect(rows == [queued]) }
        else { Issue.record("capable connection did not receive a session list") }
        await host.stop()
    }

    private func withFixture(
        _ body: @MainActor (UnifiedProjectionLoopbackFixture) async throws -> Void
    ) async throws {
        let fixture = try await UnifiedProjectionLoopbackFixture()
        do {
            try await body(fixture)
            await fixture.stop()
        } catch {
            await fixture.stop()
            throw error
        }
    }

    private func spawnedWorkerID(_ result: OrchestraWorkerResult) throws -> SessionID {
        guard case .spawned(let workerID, _, _) = result else {
            Issue.record("expected a spawned Orchestra worker, got \(result)")
            throw UnifiedProjectionFixtureError.workerDidNotSpawn
        }
        return workerID
    }
}

private extension NucleicWorkerProgress {
    var workingAndWaiting: (Int, Int) { (running, queued) }
}

private extension Array where Element == NucleicAppEvent {
    var hasAcceptedAndTerminal: Bool {
        var accepted = false
        var terminal = false
        for event in self {
            switch event.event {
            case .accepted: accepted = true
            case .completed, .failed: terminal = true
            case .projectionInvalidated, .materializationProgress: break
            }
        }
        return accepted && terminal
    }
}

private extension GitTestRepo {
    var buildInvocationCount: Int {
        read("projection-build.log")?.split(whereSeparator: \.isNewline).count ?? 0
    }
}

private func requireEventually(
    _ description: String,
    timeout: Duration = .seconds(20),
    _ condition: @escaping @Sendable () async -> Bool
) async throws {
    let reached = await hydrangeaEventually(timeout: timeout, condition)
    guard reached else { throw UnifiedProjectionFixtureError.timeout(description) }
}

private enum UnifiedProjectionFixtureError: Error {
    case workerDidNotSpawn
    case timeout(String)
}

private actor UnifiedProjectionApprovalProbe {
    private var pending: ApprovalRequest?
    private var resolved: ApprovalResolved?

    func record(_ request: ApprovalRequest) { pending = request }
    func record(_ resolution: ApprovalResolved) { resolved = resolution }
    func request() -> ApprovalRequest? { pending }
    func resolution() -> ApprovalResolved? { resolved }
}

@MainActor
private final class UnifiedProjectionLoopbackFixture {
    let ownerEndpoint = UnifiedProjectionEndpoint(host: "owner.loopback", port: 43_001)
    let viewerEndpoint = UnifiedProjectionEndpoint(host: "viewer.loopback", port: 44_001)
    let ownerRepo: GitTestRepo
    let viewerRepo: GitTestRepo
    let owner: AppStore
    let viewer: AppStore
    let approvalProbe = UnifiedProjectionApprovalProbe()
    let runGate = AppNodeSuspensionGate()
    let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

    init() async throws {
        ownerRepo = try await GitTestRepo(controlled: true)
        viewerRepo = try await GitTestRepo()
        try ownerRepo.write(
            "Makefile",
            "build:\n\t@echo build >> projection-build.log\n")
        let now = fixedNow
        let probe = approvalProbe
        let gate = runGate

        owner = AppStore(
            database: try GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: { now }),
            transcriptsDir: URL(fileURLWithPath: ownerRepo.container)
                .appendingPathComponent("transcripts"),
            now: { now }
        ) { session in
            ScriptedBackend(now: { now }) { events, approvals in
                events.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "owner-\(events.sessionID.rawValue)", model: "test",
                    cwd: session.worktreePath ?? session.projectID.rawValue,
                    toolNames: ["Write"])))
                if session.orchestraTask == "approval worker" {
                    let request = ApprovalRequest(
                        id: .generate(), sessionID: events.sessionID, toolCallID: "write-1",
                        toolName: "Write", input: .object(["path": .string("accepted.txt")]),
                        title: "Write accepted.txt", risk: .write, createdAt: now)
                    await probe.record(request)
                    events.emit(.approvalRequested(request))
                    let resolution = await approvals.waitForDecision(request)
                    await probe.record(resolution)
                    events.emit(.approvalResolved(resolution))
                } else {
                    await gate.wait()
                }
                events.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                events.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        viewer = AppStore(
            database: try GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: { now }),
            transcriptsDir: URL(fileURLWithPath: viewerRepo.container)
                .appendingPathComponent("transcripts"),
            now: { now }
        ) { session in
            ScriptedBackend(now: { now }) { events, _ in
                events.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "viewer-\(events.sessionID.rawValue)", model: "test",
                    cwd: session.worktreePath ?? session.projectID.rawValue, toolNames: [])))
                events.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                events.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }

        owner.syncHostName = "Owner Mac"
        viewer.syncHostName = "Viewer Mac"
        owner.meshAutoApprovePairing = true
        viewer.meshAutoApprovePairing = true
        owner.defaultOrchestraMaxConcurrentWorkers = 1
        ownerEndpoint.dialer.connect(to: viewerEndpoint.listener)
        viewerEndpoint.dialer.connect(to: ownerEndpoint.listener)

        AppStore.hydrangeaNodeServerDependenciesOverride = {
            [owner, viewer, ownerEndpoint, viewerEndpoint] store, live in
            if store === owner { return ownerEndpoint.install(in: live) }
            if store === viewer { return viewerEndpoint.install(in: live) }
            return live
        }
        owner.startUnifiedProjection()
        viewer.startUnifiedProjection()
        await owner.startSyncServer()
        await viewer.startSyncServer()
        try await requireEventually("the two Hydrangea nodes did not start") {
            await MainActor.run {
                self.owner.syncRunning && self.viewer.syncRunning
                    && self.owner.hydrangeaNode != nil && self.viewer.hydrangeaNode != nil
            }
        }

        await owner.beginPairing()
        let code = try #require(owner.pairingQR)
        try await viewer.joinMesh(with: code)
        try await requireEventually("the paired AppStores did not converge as ready peers") {
            await MainActor.run {
                self.owner.meshPeers.contains {
                    $0.deviceID == self.viewerEndpoint.identity.hostID && $0.connected
                        && $0.canServeUnifiedProjection && $0.canServeTreeApprovals
                        && $0.canRouteAppMessages
                } && self.viewer.meshPeers.contains {
                    $0.deviceID == self.ownerEndpoint.identity.hostID && $0.connected
                        && $0.canServeUnifiedProjection && $0.canServeTreeApprovals
                        && $0.canRouteAppMessages
                } && self.owner.projectionHostIsReady(self.viewerEndpoint.identity.hostID)
                    && self.viewer.projectionHostIsReady(self.ownerEndpoint.identity.hostID)
            }
        }
    }

    func now() -> Date { fixedNow }

    func stop() async {
        await runGate.release()
        await viewer.stopSyncServer()
        await owner.stopSyncServer()
        AppStore.hydrangeaNodeServerDependenciesOverride = nil
        viewerRepo.cleanup()
        ownerRepo.cleanup()
    }
}

private final class UnifiedProjectionEndpoint: @unchecked Sendable {
    let identity = DeviceIdentity()
    let store = InMemoryPairedDeviceStore()
    let listener = ManualListener()
    let dialer = UnifiedProjectionDialer()
    let host: String
    let port: UInt16

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    func install(in live: HydrangeaNodeServerDependencies) -> HydrangeaNodeServerDependencies {
        var dependencies = live
        dependencies.identityLoader = HydrangeaNodeIdentityLoader(load: { [identity] in identity })
        dependencies.pairedStoreFactory = HydrangeaPairedStoreFactory(
            makeStore: { [store] _ in store },
            resetStore: { _, store in
                for device in await store.all() { await store.remove(device.deviceID) }
            })
        dependencies.pairedStoreURL = nil
        dependencies.listenerFactory = HydrangeaListenerFactory(
            makeLANListener: { [listener, host, port] _ in
                HydrangeaLANListenerCandidate(
                    listener: listener, assignedPort: { port }, localHost: { host })
            },
            makeComposite: live.listenerFactory.makeComposite)
        dependencies.hostFactory = HydrangeaHostFactory(
            makeHost: { identity, bridge, store, pushRelay, direct, membership in
                SyncHost(
                    identity: identity, bridge: bridge, store: store,
                    pushRelay: pushRelay, relayMembership: membership,
                    dedupGrace: .milliseconds(20), directPathEnabled: direct)
            },
            startHost: { host, listener in try await host.start(listener: listener) },
            stopHost: { host in await host.stop() })
        var clientDependencies = dependencies.clientDependencies
        clientDependencies.peerRuntimeFactory = HydrangeaPeerRuntimeFactory {
            [dialer] _, identity, store, discovery, inheritedConfig in
            var config = inheritedConfig
            config.maxReconnectDelay = .milliseconds(50)
            config.idleRecheckDelay = .milliseconds(50)
            config.directEnabled = false
            return UnifiedProjectionPeerRuntime(client: PeerClient(
                identity: identity, store: store, dialer: dialer,
                config: config, discovery: discovery))
        }
        clientDependencies.discoveryFactory = HydrangeaLANDiscoveryFactory { _ in nil }
        clientDependencies.pathMonitorFactory = HydrangeaPathMonitorFactory { _, _ in nil }
        dependencies.clientDependencies = clientDependencies
        return dependencies
    }
}

private final class UnifiedProjectionDialer: PeerDialer, @unchecked Sendable {
    private let lock = NSLock()
    private var destination: ManualListener?
    private var enabled = true
    private var channels: [MemoryChannel] = []

    func connect(to listener: ManualListener) {
        lock.withLock { destination = listener }
    }

    func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
        let destination = lock.withLock { enabled ? destination : nil }
        guard let destination else {
            throw PeerDialError.unreachable("loopback route is disconnected")
        }
        let pair = MemoryChannel.pair(transport: endpoint.transport)
        lock.withLock { channels.append(pair.client) }
        destination.push(pair.server)
        return pair.client
    }

    func disconnectAndBlock() {
        let open = lock.withLock { () -> [MemoryChannel] in
            enabled = false
            let open = channels
            channels.removeAll()
            return open
        }
        for channel in open { channel.close() }
    }

    func reconnect() { lock.withLock { enabled = true } }
}

/// Test-only forwarding wrapper: production's equivalent is private because app code receives it
/// solely through the runtime factory seam.
private struct UnifiedProjectionPeerRuntime: HydrangeaPeerClientRuntime {
    let client: PeerClient

    func setMeshRosterHandler(
        _ handler: @escaping @Sendable (MeshRosterPush, String) async -> Void
    ) async { await client.setMeshRosterHandler(handler) }
    func setRunnerPoolCredentialHandler(
        _ handler: @escaping @Sendable (WireRunnerPoolCredential) async -> Void
    ) async { await client.setRunnerPoolCredentialHandler(handler) }
    func setCredentialHandlers(
        manifest: @escaping @Sendable () async -> CredentialManifest?,
        seal: @escaping @Sendable (WireCredentialNeed) async -> SealedCredentialEnvelope?,
        landUpdate: @escaping @Sendable (SealedCredentialEnvelope) async -> Void,
        landRevocation: @escaping @Sendable ([CredentialTombstone], String) async -> Void
    ) async {
        await client.setCredentialHandlers(
            manifest: manifest, seal: seal, landUpdate: landUpdate,
            landRevocation: landRevocation)
    }
    func setIntelligenceExecutor(
        _ handler: @escaping @Sendable (WireIntelligenceRequest) async -> WireIntelligenceResult
    ) async { await client.setIntelligenceExecutor(handler) }
    func setCastHandlers(
        cursors: @escaping @Sendable () async -> [CastCursor],
        ingest: @escaping @Sendable (PeerClient.PeerCastEvent, String) async -> Void
    ) async { await client.setCastHandlers(cursors: cursors, ingest: ingest) }
    func setRevertHandler(
        _ handler: @escaping @Sendable (SessionID, UInt64, UInt64?, String) async -> Void
    ) async { await client.setRevertHandler(handler) }
    func setChatStartedHandler(
        _ handler: @escaping @Sendable (WireChatStarted, String) async -> Void
    ) async { await client.setChatStartedHandler(handler) }
    func setProjectCreatedHandler(
        _ handler: @escaping @Sendable (WireProjectCreated, String) async -> Void
    ) async { await client.setProjectCreatedHandler(handler) }
    func setAppMessageHandler(
        _ handler: @escaping @Sendable (String, JSONValue, String) async -> Void
    ) async { await client.setAppMessageHandler(handler) }
    func setLocalAddresses(_ addresses: PeerAddresses?) async {
        await client.setLocalAddresses(addresses)
    }
    func start() async throws -> AsyncStream<[PeerClient.PeerPresence]> { await client.start() }
    func stop() async { await client.stop() }
    func presences() async -> [PeerClient.PeerPresence] { await client.presences() }
    func reconcile() async { await client.reconcile() }
    func pair(with code: String) async throws -> PeerClient.PeerPresence {
        try await client.pair(with: code)
    }
    func pushRoster(_ push: MeshRosterPush) async { await client.pushRoster(push) }
    func pushCredentialRevocation(_ tombstones: [CredentialTombstone]) async {
        await client.pushCredentialRevocation(tombstones)
    }
    func networkPathChanged() async { await client.networkPathChanged() }
    func openRemoteSession(
        _ sessionID: SessionID, on deviceID: String, sinceSeq: UInt64?
    ) async -> AsyncStream<PeerClient.RemoteSessionUpdate> {
        await client.openRemoteSession(sessionID, on: deviceID, sinceSeq: sinceSeq)
    }
    func closeRemoteSession() async { await client.closeRemoteSession() }
    func sendRemoteInput(
        _ input: AgentInput, to sessionID: SessionID, on deviceID: String
    ) async -> SyncClient.SendResult {
        await client.sendRemoteInput(input, to: sessionID, on: deviceID)
    }
    func respondRemoteApproval(
        _ id: ApprovalID, _ decision: Decision, on deviceID: String
    ) async -> SyncClient.SendResult { await client.respondRemoteApproval(id, decision, on: deviceID) }
    func sendCommand(_ message: ClientMsg, to deviceID: String) async -> SyncClient.SendResult {
        await client.sendCommand(message, to: deviceID)
    }
    func fetchTranscript(
        _ sessionID: SessionID, afterSeq: UInt64, from deviceID: String
    ) async -> AsyncStream<PeerClient.TranscriptFetchUpdate> {
        await client.fetchTranscript(sessionID, afterSeq: afterSeq, from: deviceID)
    }
    func canTransfer(to deviceID: String) async -> Bool { await client.canTransfer(to: deviceID) }
    func openTransferChannel(to deviceID: String) async -> (any TransferChannel)? {
        await client.openTransferChannel(to: deviceID)
    }
    func closeTransferChannel(to deviceID: String) async {
        await client.closeTransferChannel(to: deviceID)
    }
    func setHydrangeaHeadObserver(
        _ observer: @escaping @Sendable (HydrangeaHead, String) async -> Void
    ) async { await client.setHydrangeaHeadObserver(observer) }
    func fetchHydrangeaHeads(
        projectUUID: UUID?, from deviceID: String
    ) async -> [HydrangeaHead]? {
        await client.fetchHydrangeaHeads(projectUUID: projectUUID, from: deviceID)
    }
    func fetchHydrangeaManifests(
        ids: [String], projectUUID: UUID, from deviceID: String
    ) async -> [String: Data] {
        await client.fetchHydrangeaManifests(
            ids: ids, projectUUID: projectUUID, from: deviceID)
    }
    func fetchHydrangeaShards(
        ids: [String], projectUUID: UUID, from deviceID: String
    ) async -> [String: Data] {
        await client.fetchHydrangeaShards(ids: ids, projectUUID: projectUUID, from: deviceID)
    }
    func hydrangeaLockAcquire(
        projectUUID: UUID, domainRef: String, sessionID: String, paths: [String],
        from deviceID: String, onQueued: @escaping @Sendable () -> Void
    ) async -> HydrangeaLockDecisionMsg.Outcome? {
        await client.hydrangeaLockAcquire(
            projectUUID: projectUUID, domainRef: domainRef, sessionID: sessionID,
            paths: paths, from: deviceID, onQueued: onQueued)
    }
    func hydrangeaLockRelease(
        projectUUID: UUID, domainRef: String, sessionID: String, paths: [String]?,
        requiredHeads: [HydrangeaHead], from deviceID: String
    ) async -> Bool {
        await client.hydrangeaLockRelease(
            projectUUID: projectUUID, domainRef: domainRef, sessionID: sessionID,
            paths: paths, requiredHeads: requiredHeads, from: deviceID)
    }
    func refreshAfterWake(reconnectStaleTransports: Bool) async {
        await client.refreshAfterWake(reconnectStaleTransports: reconnectStaleTransports)
    }
}
