import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaContinuity

@testable import HydrangeaNode

@Suite("HydrangeaNode dispatch seam")
struct HydrangeaDispatchSeamTests {
    @Test("Fresh dispatch parks once and project removal cascades")
    func parksWhenNoRunnerAndClearsOnProjectDelete() async throws {
        let store = InMemoryMeshDispatchStore()
        let delegate = FakeDispatchDelegate(dispatchStore: store)
        let node = NodeTestRuntime(dispatchDelegate: delegate).makeNode(enabled: [])

        let result = await node.dispatch(chat: Self.chat())
        guard case .parked = result else {
            Issue.record("Expected the dispatch to park, got \(result)")
            return
        }
        #expect(await node.parkedDispatchCount() == 1)
        await node.removeParkedDispatches(projectID: Self.projectID)
        #expect(await node.parkedDispatchCount() == 0)
    }

    @Test("The dispatching device is structurally excluded")
    func neverLandsOnTheDispatchingDeviceItself() async {
        let store = InMemoryMeshDispatchStore()
        let delegate = FakeDispatchDelegate(dispatchStore: store)
        let node = NodeTestRuntime(dispatchDelegate: delegate).makeNode(enabled: [])

        let result = await node.dispatch(chat: Self.chat(candidates: [
            Self.candidate(hostID: Self.originID)
        ]))
        guard case .parked = result else {
            Issue.record("The origin device must never be selected")
            return
        }
        #expect(await node.parkedDispatchCount() == 1)
    }

    @Test("Drain contexts are advisory by record id")
    func drainSkipsRecordsMissingContextAndIgnoresStaleContext() async throws {
        let store = InMemoryMeshDispatchStore()
        try await store.enqueueMeshDispatch(Self.record(id: "on-disk"))
        let delegate = FakeDispatchDelegate(dispatchStore: store)
        let node = NodeTestRuntime(dispatchDelegate: delegate).makeNode(enabled: [])

        let resolutions = await node.drainParkedDispatches(contexts: [
            HydrangeaQueuedDispatchContext(recordID: "already-gone", chat: Self.chat())
        ])
        #expect(resolutions.isEmpty)
        #expect(await store.snapshot().map(\.id) == ["on-disk"])
    }

    @Test("Concurrent drains perform one store pass")
    func concurrentDrainsRunOnce() async throws {
        let gate = NodeTestSuspensionGate()
        let store = InMemoryMeshDispatchStore(readGate: gate)
        try await store.enqueueMeshDispatch(Self.record(id: "parked"))
        let delegate = FakeDispatchDelegate(dispatchStore: store)
        let node = NodeTestRuntime(dispatchDelegate: delegate).makeNode(enabled: [])
        let contexts = [
            HydrangeaQueuedDispatchContext(recordID: "parked", chat: Self.chat())
        ]

        let first = Task { await node.drainParkedDispatches(contexts: contexts) }
        await gate.waitUntilReached()
        async let second = node.drainParkedDispatches(contexts: contexts)
        async let third = node.drainParkedDispatches(contexts: contexts)
        async let fourth = node.drainParkedDispatches(contexts: contexts)
        let followers = await (second, third, fourth)
        #expect(followers.0.isEmpty)
        #expect(followers.1.isEmpty)
        #expect(followers.2.isEmpty)
        await gate.release()
        _ = await first.value
        #expect(await store.readCount() == 1)
    }

    @Test("Acknowledged start routes to the node's dispatch delegate")
    func acknowledgedStartRoutesByOwnership() async {
        let nodeOwnedDispatch = FakeDispatchDelegate(runResult: WireChatStarted(
            requestID: "ignored",
            sessionID: SessionID(rawValue: "node-session")))
        let nodeOwnedRuntime = NodeTestRuntime(
            dispatchDelegate: nodeOwnedDispatch)
        let nodeOwned = nodeOwnedRuntime.makeNode(enabled: [])
        let nodeAdapter = HydrangeaServerBridgeAdapter(
            node: nodeOwned,
            generationID: 1,
            hostBridge: HydrangeaHostDelegateBridge(delegate: nodeOwnedRuntime.delegate),
            transferPayloadsAvailable: false)
        let request = StartChatRequest(
            projectID: Self.projectID,
            message: "inbound",
            requestID: "required-id")
        let nodeAnswer = await nodeAdapter.startChatAcknowledged(
            request,
            requestID: "required-id")
        #expect(nodeAnswer.requestID == "required-id")
        #expect(nodeAnswer.sessionID == SessionID(rawValue: "node-session"))
        #expect(await nodeOwnedDispatch.recordedRunRequestIDs() == ["required-id"])
    }

    @Test("Nil request id and create-project remain host-control routes")
    func directStartAndCreateProjectNeverReachDispatch() async throws {
        let dispatch = FakeDispatchDelegate()
        let runtime = NodeTestRuntime(
            dispatchDelegate: dispatch)
        let node = runtime.makeNode(enabled: [])
        let adapter = HydrangeaServerBridgeAdapter(
            node: node,
            generationID: 1,
            hostBridge: HydrangeaHostDelegateBridge(delegate: runtime.delegate),
            transferPayloadsAvailable: false)

        let direct = StartChatRequest(projectID: Self.projectID, message: "from phone")
        try await adapter.startChat(direct)
        #expect(await runtime.delegate.directStarts() == [direct])
        #expect(await dispatch.recordedRunCallCount() == 0)

        _ = try? await adapter.createProject(WireCreateProjectRequest(
            gitURL: "https://example.test/repo.git",
            requestID: "project-request"))
        #expect(await dispatch.recordedCreateCallCount() == 0)
    }

    @Test("Timeout retry reuses the request id then lands")
    func retryReusesTheRequestIDThenLands() async throws {
        let clock = NodeTestClockProbe()
        let store = InMemoryMeshDispatchStore()
        let dispatch = FakeDispatchDelegate(dispatchStore: store)
        let runtime = NodeTestRuntime(
            // The probe models the dispatch acknowledgement deadlines only — the first
            // attempt's ten seconds and the retry's five. The durability producer's tick
            // shares the ten-second period, so keep the producer out entirely, and keep the
            // node's other maintenance timers on the real clock.
            durabilityRuntimeFactory: .nodeTestInert,
            timeoutClock: clock,
            probedSleepDurations: [.seconds(10), .seconds(5)],
            dispatchDelegate: dispatch)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        runtime.client(generation: 1).emitPresence([
            PeerClient.PeerPresence(
                deviceID: "peer-a",
                label: "Peer A",
                connected: true,
                canReceiveSessionTransfer: true,
                canAcknowledgeDispatch: true),
        ])
        while await node.diagnostics.clientSnapshot().peerCount != 1 { await Task.yield() }
        await runtime.client(generation: 1).emitCast(
            .live([Self.presenceCast(hostID: "peer-a", sequence: 1)]),
            from: "peer-a")

        let task = Task {
            await node.dispatch(chat: Self.nodeOwnedChat())
        }
        await runtime.sendSignal.waitUntilCount(1)
        await clock.waitUntilSleeping(1)
        await clock.releaseOne(duration: .seconds(10))
        await runtime.sendSignal.waitUntilCount(2)
        await clock.waitUntilSleeping(2)

        let chats = runtime.client(generation: 1).snapshot().sentCommands.compactMap { command in
            if case .chat(let requestID) = command.kind { return requestID }
            return nil
        }
        #expect(chats.count == 2)
        let requestID = try #require(chats.first ?? nil)
        #expect(chats == [requestID, requestID])
        await runtime.client(generation: 1).emitChatStarted(
            WireChatStarted(
                requestID: requestID,
                sessionID: SessionID(rawValue: "landed-session")),
            from: "peer-a")

        let result = await task.value
        guard case .landed(let landing) = result else {
            Issue.record("Expected a landing after the retry, got \(result)")
            await clock.releaseAll()
            await node.stop()
            return
        }
        #expect(landing.hostID == "peer-a")
        #expect(landing.sessionID == SessionID(rawValue: "landed-session"))
        #expect(await node.parkedDispatchCount() == 0)
        await clock.releaseAll()
        await node.stop()
    }

    @Test("The origin's SSH-over-cloudflared setting reaches the start request on the wire")
    func cloudflaredFlagRidesTheStartRequest() async throws {
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: .nodeTestInert,
            dispatchDelegate: FakeDispatchDelegate(dispatchStore: InMemoryMeshDispatchStore()))
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        runtime.client(generation: 1).emitPresence([
            PeerClient.PeerPresence(
                deviceID: "peer-a",
                label: "Peer A",
                connected: true,
                canReceiveSessionTransfer: true,
                canAcknowledgeDispatch: true),
        ])
        while await node.diagnostics.clientSnapshot().peerCount != 1 { await Task.yield() }
        await runtime.client(generation: 1).emitCast(
            .live([Self.presenceCast(hostID: "peer-a", sequence: 1)]),
            from: "peer-a")

        let task = Task {
            await node.dispatch(chat: Self.nodeOwnedChat(sshOverCloudflared: true))
        }
        await runtime.sendSignal.waitUntilCount(1)
        let sent = try #require(runtime.client(generation: 1).snapshot().sentStartChats.first)
        // The origin device is authoritative for whether this project's `origin` is only
        // reachable through a Cloudflare tunnel, so it states the value rather than letting the
        // accepting host guess (see `CloudflaredSSH`).
        #expect(sent.sshOverCloudflared == true)
        await runtime.client(generation: 1).emitChatStarted(
            WireChatStarted(
                requestID: try #require(sent.requestID),
                sessionID: SessionID(rawValue: "tunnelled-session")),
            from: "peer-a")
        _ = await task.value
        await node.stop()
    }

    private static let projectID = ProjectID(rawValue: "project-local")
    private static let targetProjectID = ProjectID(rawValue: "project-peer")
    private static let originID = "origin-device"

    private static func descriptor(
        id: ProjectID = projectID
    ) -> ProjectDescriptor {
        ProjectDescriptor(
            projectID: id,
            name: "Demo",
            rootCommitSHA: "root-sha",
            normalizedRemote: "example.test/repo",
            defaultBranch: "main")
    }

    private static func candidate(hostID: String) -> HydrangeaDispatchCandidate {
        HydrangeaDispatchCandidate(
            hostID: hostID,
            presence: RunnerPresence(
                hostName: hostID,
                kind: .mac,
                canRunAgents: true,
                acceptsMeshDispatch: true,
                activeSessionCount: 0,
                maxConcurrent: nil,
                backends: [],
                projects: [descriptor(id: targetProjectID)],
                canCreateProjects: true,
                updatedAt: Date(timeIntervalSince1970: 1_704_164_645)),
            live: true,
            canAcknowledgeDispatch: true)
    }

    private static func chat(
        candidates: [HydrangeaDispatchCandidate] = []
    ) -> HydrangeaChatDispatch {
        HydrangeaChatDispatch(
            projectID: projectID,
            projectName: "Demo",
            project: descriptor(),
            cloneURL: "https://example.test/repo.git",
            cloneBranch: "main",
            message: "run the suite",
            context: HydrangeaDispatchContext(
                candidates: candidates,
                excludedHostIDs: [originID],
                originDeviceID: originID))
    }

    private static func nodeOwnedChat(sshOverCloudflared: Bool? = nil) -> HydrangeaChatDispatch {
        HydrangeaChatDispatch(
            projectID: projectID,
            projectName: "Demo",
            project: descriptor(),
            cloneURL: "https://example.test/repo.git",
            cloneBranch: "main",
            message: "run the suite",
            sshOverCloudflared: sshOverCloudflared)
    }

    private static func presenceCast(hostID: String, sequence: UInt64) -> WireCast {
        let presence = candidate(hostID: hostID).presence
        return WireCast(
            originHostID: hostID,
            channel: MeshCastChannel.runnerPresence,
            castSeq: sequence,
            mode: .state,
            key: hostID,
            typeID: RunnerPresence.typeID,
            payload: presence.encodedCastPayload()!,
            sentAt: Date(timeIntervalSince1970: 1_704_164_645))
    }

    private static func record(id: String) -> MeshDispatchRecord {
        MeshDispatchRecord(
            id: id,
            projectID: projectID,
            message: "run the suite",
            model: nil,
            effort: nil,
            auto: nil,
            createdAt: Date(timeIntervalSince1970: 1_704_164_645))
    }
}

@Suite("HydrangeaDiagnostics dispatch facade")
struct HydrangeaDiagnosticsDispatchTests {
    @Test("mesh, host, peers, graph, transfers, and summary expose node-owned truth")
    func promotedDiagnosticsReadNodeState() async {
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: .nodeTestInert,
            dispatchDelegate: FakeDispatchDelegate())
        let node = runtime.makeNode(enabled: [.lan])

        #expect(await node.diagnostics.selfHost
            == HostInfo(hostID: "node-test-host", hostName: "Node Test Host"))
        #expect(await node.diagnostics.mesh.state == .off)

        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        runtime.client(generation: 1).emitPresence([
            PeerClient.PeerPresence(
                deviceID: "peer-a",
                label: "Peer A",
                connected: true,
                canReceiveSessionTransfer: true),
        ])
        while await node.diagnostics.clientSnapshot().peerCount != 1 { await Task.yield() }

        let mesh = await node.diagnostics.mesh
        #expect(mesh.state == .running)
        #expect(mesh.connectedPeerCount == 1)
        #expect(mesh.totalPeerCount == 1)
        #expect(await node.diagnostics.peers.map(\.deviceID) == ["peer-a"])
        let graph = await node.diagnostics.graph
        #expect(graph.nodes.contains { $0.id == "node-test-host" && $0.isSelf })
        #expect(graph.nodes.contains { $0.id == "peer-a" && $0.online })
        #expect(graph.edges.contains {
            $0.from == "node-test-host" && $0.to == "peer-a" && $0.online
        })
        #expect(await node.diagnostics.transferDiagnostics().isEmpty)

        let summary = await node.diagnostics.summary()
        #expect(summary.meshState == .running)
        #expect(summary.connectedPeerCount == 1)
        #expect(summary.totalPeerCount == 1)
        #expect(!summary.storeAvailable)
        #expect(summary.blockedProjectCount == 0)
        #expect(summary.missingKeyProjectCount == 0)
        #expect(summary.quarantinedItemCount == 0)
        #expect(!summary.isStoreEmpty)
        #expect(summary.emptyProjectCount == 0)
        #expect(summary.projectCount == 0)
        #expect(summary.shardCount == 0)

        await node.stop()
    }

    @Test("connected peer count is the inbound and outbound device union")
    func connectedPeerCountUsesDeviceUnion() {
        let peers = [
            MeshPeer(deviceID: "both", label: "Both", kind: .mac, connected: true),
            MeshPeer(deviceID: "outbound", label: "Outbound", kind: .mac, connected: true),
            MeshPeer(deviceID: "offline", label: "Offline", kind: .mac, connected: false),
        ]

        #expect(MeshStatus.connectedPeerUnionCount(
            inboundConnectedDeviceIDs: ["both", "inbound"], meshPeers: peers) == 3)
    }

    @Test("summary pins each sidebar count and distinguishes unavailable from empty")
    func summaryPreservesDistinctSidebarInputs() async {
        let node = NodeTestRuntime(
            durabilityRuntimeFactory: .nodeTestInert,
            dispatchDelegate: FakeDispatchDelegate()
        ).makeNode(enabled: [])
        let mesh = MeshStatus(
            state: .running,
            enabledTransports: [.lan, .relay],
            activeTransports: [.lan],
            transportRows: [],
            connectedPeerCount: 5,
            totalPeerCount: 8,
            connectedControllerCount: 6,
            pairedDeviceCount: 7)
        let store = distinctDiagnosticsSummaryStoreSnapshot()

        await node.diagnostics.installSummarySnapshotProviders(
            mesh: { mesh }, store: { store })
        let populated = await node.diagnostics.summary()
        #expect(populated.connectedPeerCount == 5)
        #expect(populated.totalPeerCount == 8)
        #expect(populated.connectedControllerCount == 6)
        #expect(populated.pairedDeviceCount == 7)
        #expect(populated.storeAvailable)
        #expect(populated.blockedProjectCount == 2)
        #expect(populated.missingKeyProjectCount == 3)
        #expect(populated.quarantinedItemCount == 11)
        #expect(!populated.isStoreEmpty)
        #expect(populated.emptyProjectCount == 1)
        #expect(populated.projectCount == 4)
        #expect(populated.shardCount == 17)

        await node.diagnostics.installSummarySnapshotProviders(
            mesh: { mesh }, store: { .init(projects: [], blocked: [], peers: []) })
        let empty = await node.diagnostics.summary()
        #expect(empty.storeAvailable)
        #expect(empty.isStoreEmpty)
        #expect(empty.blockedProjectCount == 0)
        #expect(empty.missingKeyProjectCount == 0)
        #expect(empty.quarantinedItemCount == 0)
        #expect(empty.emptyProjectCount == 0)
        #expect(empty.projectCount == 0)
        #expect(empty.shardCount == 0)
    }

    @Test("transfer diagnostic bridge enums remain raw-value complete")
    func transferDiagnosticBridgeParity() {
        #expect(HydrangeaNode.transferDiagnosticDirectionSourceRawValues
            == Set(TransferDiagnostic.Direction.allCases.map(\.rawValue)))
        #expect(HydrangeaNode.transferDiagnosticStatusSourceRawValues
            == Set(TransferDiagnostic.Status.allCases.map(\.rawValue)))
    }

    @Test("transfer diagnostics preserve persistence ordering")
    func transferDiagnosticsPreserveProviderOrder() async {
        let node = NodeTestRuntime().makeNode(enabled: [])
        let newer = TransferDiagnostic(
            transferID: "newer",
            sessionID: SessionID(rawValue: "session-newer"),
            direction: .outbound,
            peerDeviceID: "peer-newer",
            status: .streaming,
            createdAt: Date(timeIntervalSince1970: 20),
            updatedAt: Date(timeIntervalSince1970: 20))
        let older = TransferDiagnostic(
            transferID: "older",
            sessionID: SessionID(rawValue: "session-older"),
            direction: .inbound,
            peerDeviceID: "peer-older",
            status: .staging,
            createdAt: Date(timeIntervalSince1970: 10),
            updatedAt: Date(timeIntervalSince1970: 10))
        node.diagnostics.installTransferDiagnosticsProvider { [newer, older] }

        #expect(await node.diagnostics.transferDiagnostics().map(\.transferID)
            == ["newer", "older"])
    }

    @Test("dispatchQueue returns the durable store ordering")
    func dispatchQueueReturnsStoreRows() async throws {
        let store = InMemoryMeshDispatchStore()
        let later = Self.record(id: "later", createdAt: Date(timeIntervalSince1970: 20))
        let earlier = Self.record(id: "earlier", createdAt: Date(timeIntervalSince1970: 10))
        try await store.enqueueMeshDispatch(later)
        try await store.enqueueMeshDispatch(earlier)
        let node = NodeTestRuntime(
            dispatchDelegate: FakeDispatchDelegate(dispatchStore: store)
        ).makeNode(enabled: [])

        #expect(await node.diagnostics.dispatchQueue() == [earlier, later])
    }

    @Test("removeQueuedDispatch durably removes only the selected row")
    func removeQueuedDispatchPersistsTargetedRemoval() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-diagnostics-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("queue.json")
        let store = FileMeshDispatchStore(url: url)
        let first = Self.record(id: "first", createdAt: Date(timeIntervalSince1970: 10))
        let target = Self.record(id: "target", createdAt: Date(timeIntervalSince1970: 20))
        let last = Self.record(id: "last", createdAt: Date(timeIntervalSince1970: 30))
        for record in [first, target, last] {
            try await store.enqueueMeshDispatch(record)
        }
        let node = NodeTestRuntime(
            dispatchDelegate: FakeDispatchDelegate(dispatchStore: store)
        ).makeNode(enabled: [])

        await node.diagnostics.removeQueuedDispatch(id: target.id)

        let reopened = FileMeshDispatchStore(url: url)
        #expect(try await reopened.queuedMeshDispatches() == [first, last])
    }

    @Test("sessionDiagnostics returns the injected host truth")
    func sessionDiagnosticsMatchesProviderSnapshot() async {
        let expected = [
            HydrangeaSessionDiagnostic(
                sessionID: SessionID(rawValue: "managed-session"),
                title: "Managed session",
                projectName: "Hydrangea",
                originDeviceID: "origin-device",
                status: .awaitingInput,
                isRebalancing: true,
                lastRebalanceAttempt: Date(timeIntervalSince1970: 40),
                cooldownRemaining: 75),
        ]
        let delegate = FakeDispatchDelegate(sessionDiagnostics: expected)
        let node = NodeTestRuntime(dispatchDelegate: delegate).makeNode(enabled: [])

        #expect(await node.diagnostics.sessionDiagnostics() == expected)
    }

    private static func record(id: String, createdAt: Date) -> MeshDispatchRecord {
        MeshDispatchRecord(
            id: id,
            projectID: ProjectID(rawValue: "diagnostics-project"),
            message: "run diagnostics",
            model: nil,
            effort: nil,
            auto: nil,
            createdAt: createdAt)
    }
}
