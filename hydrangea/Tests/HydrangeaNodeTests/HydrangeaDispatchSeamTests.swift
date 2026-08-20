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

    private static func nodeOwnedChat() -> HydrangeaChatDispatch {
        HydrangeaChatDispatch(
            projectID: projectID,
            projectName: "Demo",
            project: descriptor(),
            cloneURL: "https://example.test/repo.git",
            cloneBranch: "main",
            message: "run the suite")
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
