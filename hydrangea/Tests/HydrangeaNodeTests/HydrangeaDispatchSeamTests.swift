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
            requestID: "required-id",
            from: "peer-caller")
        #expect(nodeAnswer.requestID == "required-id")
        #expect(nodeAnswer.sessionID == SessionID(rawValue: "node-session"))
        #expect(await nodeOwnedDispatch.recordedRunRequestIDs() == ["required-id"])
        // The connection's authenticated device, not anything the payload asserts about itself.
        #expect(await nodeOwnedDispatch.recordedRunSourceDeviceIDs() == ["peer-caller"])
    }

    @Test("An unauthenticated acknowledged start never reaches the delegate")
    func emptySourceDeviceIDIsRefusedBeforeTheDelegate() async {
        let dispatch = FakeDispatchDelegate(runResult: WireChatStarted(
            requestID: "ignored",
            sessionID: SessionID(rawValue: "should-not-happen")))
        let runtime = NodeTestRuntime(dispatchDelegate: dispatch)
        let node = runtime.makeNode(enabled: [])

        let answer = await node.dispatch(
            chat: StartChatRequest(
                projectID: Self.projectID,
                message: "inbound",
                requestID: "required-id"),
            requestID: "required-id",
            from: "")
        #expect(answer.sessionID == nil)
        #expect(answer.error != nil)
        #expect(await dispatch.recordedRunCallCount() == 0)
    }

    @Test("Materialize creates through the node, a plain clone stays on host control")
    func createProjectForksOnThePayloadNotTheCaller() async throws {
        let dispatch = FakeDispatchDelegate(card: RunnerPresence(
                hostName: "Node Test Host", kind: .mac, canRunAgents: true,
                acceptsMeshDispatch: true, activeSessionCount: 0, maxConcurrent: nil,
                backends: [], projects: [], canCreateProjects: true,
                updatedAt: Date(timeIntervalSince1970: 1_704_164_645),
                canMaterializeProjects: true), createResult: WireProjectCreated(
                    requestID: "materialize-request",
                    projectID: Self.targetProjectID,
                    acquisition: .materialized))
        let runtime = NodeTestRuntime(dispatchDelegate: dispatch)
        let node = runtime.makeNode(enabled: [])
        let adapter = HydrangeaServerBridgeAdapter(
            node: node,
            generationID: 1,
            hostBridge: HydrangeaHostDelegateBridge(delegate: runtime.delegate),
            transferPayloadsAvailable: false)

        let materialized = try await adapter.createProject(
            WireCreateProjectRequest(
                gitURL: "",
                branch: "main",
                name: "Demo",
                requestID: "materialize-request",
                materialize: Self.materializeSource()),
            from: "peer-caller")
        #expect(materialized.projectID == Self.targetProjectID)
        #expect(materialized.acquisition == .materialized)
        #expect(await dispatch.recordedCreateCallCount() == 1)
        #expect(await dispatch.recordedCreateSourceDeviceIDs() == ["peer-caller"])

        _ = try? await adapter.createProject(
            WireCreateProjectRequest(
                gitURL: "https://example.test/repo.git",
                requestID: "clone-request"),
            from: "peer-caller")
        // Still one: the clone arm never reaches the node's materialization seam.
        #expect(await dispatch.recordedCreateCallCount() == 1)
    }

    @Test("An unauthenticated materialization never reaches the delegate")
    func materializeRefusesAnEmptySourceDeviceID() async {
        let dispatch = FakeDispatchDelegate(createResult: WireProjectCreated(
            requestID: "materialize-request",
            projectID: Self.targetProjectID))
        let node = NodeTestRuntime(dispatchDelegate: dispatch).makeNode(enabled: [])

        await #expect(throws: WireError.self) {
            _ = try await node.materializeProject(
                WireCreateProjectRequest(
                    gitURL: "",
                    branch: "main",
                    name: "Demo",
                    requestID: "materialize-request",
                    materialize: Self.materializeSource()),
                from: "")
        }
        #expect(await dispatch.recordedCreateCallCount() == 0)
    }

    @Test("A closed live materialization gate refuses transiently before forwarding")
    func materializeRefusesWhenTheLiveGateCloses() async {
        let dispatch = FakeDispatchDelegate(createResult: WireProjectCreated(
            requestID: "materialize-request",
            projectID: Self.targetProjectID))
        let node = NodeTestRuntime(dispatchDelegate: dispatch).makeNode(enabled: [])

        var refusal: WireError?
        do {
            _ = try await node.materializeProject(
                WireCreateProjectRequest(
                    gitURL: "",
                    branch: "main",
                    name: "Demo",
                    requestID: "materialize-request",
                    materialize: Self.materializeSource()),
                from: "peer-caller")
        } catch let error as WireError {
            refusal = error
        } catch {
            Issue.record("unexpected refusal: \(error)")
        }
        #expect(refusal?.message.hasPrefix(
            HydrangeaDispatchRefusalClass.transientPrefix) == true)
        #expect(await dispatch.recordedCreateCallCount() == 0)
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
            // The probe models the start deadlines only — §4.2's five-minute first attempt and
            // its thirty-second retry. The durability producer's tick is on a period of its own,
            // so keep the producer out entirely, and keep the node's other maintenance timers on
            // the real clock.
            durabilityRuntimeFactory: .nodeTestInert,
            timeoutClock: clock,
            probedSleepDurations: [
                .seconds(HydrangeaNode.startBudgetSeconds),
                .seconds(HydrangeaNode.startRetryBudgetSeconds),
            ],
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
        await clock.releaseOne(duration: .seconds(HydrangeaNode.startBudgetSeconds))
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

    @Test("Materialization progress announces acquisition before start")
    func materializationProgressIsOrdered() async throws {
        let pin = Self.pin()
        let store = InMemoryMeshDispatchStore()
        let delegate = FakeDispatchDelegate(
            dispatchStore: store,
            placementFacts: HydrangeaPlacementFacts(
                readyHostIDs: ["peer-a"], materializeCapableHostIDs: ["peer-a"]))
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: .nodeTestInert, dispatchDelegate: delegate)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        runtime.client(generation: 1).emitPresence([
            PeerClient.PeerPresence(
                deviceID: "peer-a", label: "Peer A", connected: true,
                canAcknowledgeDispatch: true, canMaterializeProjects: true),
        ])
        while await node.diagnostics.clientSnapshot().peerCount != 1 { await Task.yield() }
        let card = RunnerPresence(
            hostName: "Peer A", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, backends: [], projects: [], canCreateProjects: true,
            updatedAt: Date(timeIntervalSince1970: 1_704_164_645),
            canMaterializeProjects: true,
            decryptableProjectKeyGenerations: [HydrangeaDecryptableProjectKey(
                projectUUID: pin.projectUUID, generation: 1)])
        await runtime.client(generation: 1).emitCast(
            .live([WireCast(
                originHostID: "peer-a", channel: MeshCastChannel.runnerPresence,
                castSeq: 1, mode: .state, key: "peer-a", typeID: RunnerPresence.typeID,
                payload: card.encodedCastPayload()!,
                sentAt: Date(timeIntervalSince1970: 1_704_164_645))]),
            from: "peer-a")

        let progress = HydrangeaDispatchProgressProbe()
        let task = Task {
            await node.dispatch(
                chat: Self.nodeOwnedChat(materializationPin: pin),
                progress: { await progress.record($0) })
        }
        await runtime.sendSignal.waitUntilCount(1)
        while (await runtime.snapshotWithNodeState()).outstandingProjectWaiters != 1 {
            await Task.yield()
        }
        let createID = try #require(
            runtime.client(generation: 1).snapshot().sentCommands.compactMap { command in
                if case .project(let requestID) = command.kind { return requestID }
                return nil
            }.first ?? nil)
        await runtime.client(generation: 1).emitProjectCreated(
            WireProjectCreated(
                requestID: createID, projectID: Self.targetProjectID,
                acquisition: .materialized),
            from: "peer-a")
        await runtime.sendSignal.waitUntilCount(2)
        while (await runtime.snapshotWithNodeState()).outstandingChatWaiters != 1 {
            await Task.yield()
        }
        let startID = try #require(
            runtime.client(generation: 1).snapshot().sentCommands.compactMap { command in
                if case .chat(let requestID) = command.kind { return requestID }
                return nil
            }.first ?? nil)
        await runtime.client(generation: 1).emitChatStarted(
            WireChatStarted(
                requestID: startID,
                sessionID: SessionID(rawValue: "materialized-session")),
            from: "peer-a")

        guard case .landed = await task.value else {
            Issue.record("materialized dispatch did not land")
            await node.stop()
            return
        }
        #expect(await progress.snapshot() == [
            .acquiring(hostID: "peer-a", acquisition: .materialized),
            .starting(hostID: "peer-a"),
        ])
        await node.stop()
    }

    @Test("A key-supply host materializes with the keys this origin sealed to it")
    func keySupplyHostReceivesSealedKeys() async throws {
        let pin = Self.pin()
        let store = InMemoryMeshDispatchStore()
        let sealed = WireHydrangeaSealedProjectKey(
            projectUUID: pin.projectUUID, generation: 1,
            box: SealedCredentialBox(
                ephemeralPublicKey: Data(repeating: 1, count: 32),
                ciphertext: Data(repeating: 2, count: 64)))
        let delegate = FakeDispatchDelegate(
            dispatchStore: store,
            placementFacts: HydrangeaPlacementFacts(
                readyHostIDs: ["peer-a"], materializeCapableHostIDs: ["peer-a"],
                keySupplyHostIDs: ["peer-a"]))
        await delegate.setSealResult([sealed])
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: .nodeTestInert, dispatchDelegate: delegate)
        let node = runtime.makeNode(enabled: [.lan])
        await Self.announceMaterializerPeer(on: node, runtime: runtime, heldKey: nil)

        let progress = HydrangeaDispatchProgressProbe()
        let task = Task {
            await node.dispatch(
                chat: Self.nodeOwnedChat(materializationPin: pin),
                progress: { await progress.record($0) })
        }
        let createID = try await Self.nextProjectRequestID(runtime: runtime, sends: 1)
        let row = try #require(await store.snapshot().first)
        #expect(row.assignedCreateRequest?.materialize?.sealedProjectKeys == [sealed])
        #expect(row.assignedCreateRequest?.materialize?.fallbackCloneURL == nil)
        let seals = await delegate.recordedSealCalls()
        #expect(seals.map(\.0) == ["peer-a"])
        #expect(seals.map(\.1) == [createID])

        await runtime.client(generation: 1).emitProjectCreated(
            WireProjectCreated(
                requestID: createID, projectID: Self.targetProjectID,
                acquisition: .materialized),
            from: "peer-a")
        try await Self.landStart(runtime: runtime, sends: 2)
        guard case .landed = await task.value else {
            Issue.record("key-supplied dispatch did not land")
            await node.stop()
            return
        }
        #expect(await progress.snapshot() == [
            .acquiring(hostID: "peer-a", acquisition: .materialized),
            .starting(hostID: "peer-a"),
        ])
        await node.stop()
    }

    @Test("A key-supply host this origin will no longer seal to is never asked to materialize")
    func emptySealSkipsMaterialization() async throws {
        let pin = Self.pin()
        let store = InMemoryMeshDispatchStore()
        let delegate = FakeDispatchDelegate(
            dispatchStore: store,
            placementFacts: HydrangeaPlacementFacts(
                readyHostIDs: ["peer-a"], materializeCapableHostIDs: ["peer-a"],
                keySupplyHostIDs: ["peer-a"]))
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: .nodeTestInert, dispatchDelegate: delegate)
        let node = runtime.makeNode(enabled: [.lan])
        await Self.announceMaterializerPeer(on: node, runtime: runtime, heldKey: nil)

        let progress = HydrangeaDispatchProgressProbe()
        let task = Task {
            await node.dispatch(
                chat: Self.nodeOwnedChat(materializationPin: pin),
                progress: { await progress.record($0) })
        }
        let createID = try await Self.nextProjectRequestID(runtime: runtime, sends: 1)
        #expect(await delegate.recordedSealCalls().map(\.0) == ["peer-a"])
        let row = try #require(await store.snapshot().first)
        #expect(row.assignedCreateRequest?.materialize == nil)
        #expect(row.assignedCreateRequest?.gitURL == "https://example.test/repo.git")

        await runtime.client(generation: 1).emitProjectCreated(
            WireProjectCreated(
                requestID: createID, projectID: Self.targetProjectID, acquisition: .cloned),
            from: "peer-a")
        try await Self.landStart(runtime: runtime, sends: 2)
        guard case .landed = await task.value else {
            Issue.record("demoted dispatch did not land")
            await node.stop()
            return
        }
        #expect(await progress.snapshot() == [
            .acquiring(hostID: "peer-a", acquisition: .cloned),
            .starting(hostID: "peer-a"),
        ])
        await node.stop()
    }

    @Test("A terminal materialization failure is retried only as a last-resort clone")
    func failedMaterializationFallsToLastResortClone() async throws {
        let pin = Self.pin()
        let store = InMemoryMeshDispatchStore()
        let delegate = FakeDispatchDelegate(
            dispatchStore: store,
            placementFacts: HydrangeaPlacementFacts(
                readyHostIDs: ["peer-a"], materializeCapableHostIDs: ["peer-a"]))
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: .nodeTestInert, dispatchDelegate: delegate)
        let node = runtime.makeNode(enabled: [.lan])
        await Self.announceMaterializerPeer(
            on: node, runtime: runtime,
            heldKey: HydrangeaDecryptableProjectKey(projectUUID: pin.projectUUID, generation: 1))

        let progress = HydrangeaDispatchProgressProbe()
        let task = Task {
            await node.dispatch(
                chat: Self.nodeOwnedChat(materializationPin: pin),
                progress: { await progress.record($0) })
        }
        let materializeID = try await Self.nextProjectRequestID(runtime: runtime, sends: 1)
        await runtime.client(generation: 1).emitProjectCreated(
            WireProjectCreated(requestID: materializeID, error: "shard fetch failed"),
            from: "peer-a")
        let cloneID = try await Self.nextProjectRequestID(runtime: runtime, sends: 2)
        #expect(cloneID != materializeID)
        let row = try #require(await store.snapshot().first)
        #expect(row.assignedCreateRequest?.materialize == nil)
        #expect(row.assignedCreateRequest?.gitURL == "https://example.test/repo.git")

        await runtime.client(generation: 1).emitProjectCreated(
            WireProjectCreated(
                requestID: cloneID, projectID: Self.targetProjectID, acquisition: .cloned),
            from: "peer-a")
        try await Self.landStart(runtime: runtime, sends: 3)
        guard case .landed = await task.value else {
            Issue.record("last-resort clone did not land")
            await node.stop()
            return
        }
        #expect(await progress.snapshot() == [
            .acquiring(hostID: "peer-a", acquisition: .materialized),
            .acquiring(hostID: "peer-a", acquisition: .cloned),
            .starting(hostID: "peer-a"),
        ])
        await node.stop()
    }

    @Test("A doubly timed-out start sticks the intent to the host it was sent to")
    func ambiguousStartPersistsItsAssignment() async throws {
        let clock = NodeTestClockProbe()
        let store = InMemoryMeshDispatchStore()
        let dispatch = FakeDispatchDelegate(dispatchStore: store)
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: .nodeTestInert,
            timeoutClock: clock,
            probedSleepDurations: [
                .seconds(HydrangeaNode.startBudgetSeconds),
                .seconds(HydrangeaNode.startRetryBudgetSeconds),
            ],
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

        let task = Task { await node.dispatch(chat: Self.nodeOwnedChat()) }
        await runtime.sendSignal.waitUntilCount(1)
        await clock.waitUntilSleeping(1)
        await clock.releaseOne(duration: .seconds(HydrangeaNode.startBudgetSeconds))
        await runtime.sendSignal.waitUntilCount(2)
        await clock.waitUntilSleeping(2)
        await clock.releaseOne(duration: .seconds(HydrangeaNode.startRetryBudgetSeconds))

        // Twice timed out is ambiguous, not failed: the session may exist on "peer-a", so the
        // intent parks rather than landing — and never reranks onto a second host behind its back.
        guard case .parked(let recordID) = await task.value else {
            Issue.record("Expected the ambiguous start to park the intent")
            await clock.releaseAll()
            await node.stop()
            return
        }
        let parked = try #require(await store.snapshot().first { $0.id == recordID })
        #expect(parked.assignedHostID == "peer-a")
        // The holder tier acquires nothing, so there is no create request to reconcile — only the
        // exact start request, which a resume must replay rather than rebuild.
        #expect(parked.assignedCreateRequest == nil)
        #expect(parked.assignedAcquisition == .held)
        #expect(parked.assignedIsCloudRunner == false)
        let sent = try #require(parked.assignedStartRequest)
        #expect(sent.projectID == Self.targetProjectID)
        let chats = runtime.client(generation: 1).snapshot().sentCommands.compactMap { command in
            if case .chat(let requestID) = command.kind { return requestID }
            return nil
        }
        #expect(chats == [sent.requestID, sent.requestID])
        await clock.releaseAll()
        await node.stop()
    }

    @Test("A failed sticky reservation sends no side effect")
    func stickyReservationPrecedesTheStartSideEffect() async throws {
        let store = AssignmentRejectingDispatchStore()
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: .nodeTestInert,
            dispatchDelegate: FakeDispatchDelegate(dispatchStore: store))
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        runtime.client(generation: 1).emitPresence([
            PeerClient.PeerPresence(
                deviceID: "peer-a", label: "Peer A", connected: true,
                canAcknowledgeDispatch: true),
        ])
        while await node.diagnostics.clientSnapshot().peerCount != 1 { await Task.yield() }
        await runtime.client(generation: 1).emitCast(
            .live([Self.presenceCast(hostID: "peer-a", sequence: 1)]), from: "peer-a")

        guard case .parked = await node.dispatch(chat: Self.nodeOwnedChat()) else {
            Issue.record("The safely unattempted dispatch should remain parked")
            await node.stop()
            return
        }
        #expect(runtime.client(generation: 1).snapshot().sentCommands.isEmpty)
        let row = try #require(await store.snapshot().first)
        #expect(row.assignedHostID == nil)
        #expect(await store.rejectedAssignmentCount() == 1)
        await node.stop()
    }

    @Test("A non-terminal refusal retries the same sticky request")
    func transientRefusalStaysOnTheSameHostAndID() async throws {
        let store = InMemoryMeshDispatchStore()
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: .nodeTestInert,
            dispatchDelegate: FakeDispatchDelegate(dispatchStore: store))
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        runtime.client(generation: 1).emitPresence([
            PeerClient.PeerPresence(
                deviceID: "peer-a", label: "Peer A", connected: true,
                canAcknowledgeDispatch: true),
            PeerClient.PeerPresence(
                deviceID: "peer-b", label: "Peer B", connected: true,
                canAcknowledgeDispatch: true),
        ])
        while await node.diagnostics.clientSnapshot().peerCount != 2 { await Task.yield() }
        await runtime.client(generation: 1).emitCast(
            .live([Self.presenceCast(hostID: "peer-a", sequence: 1)]), from: "peer-a")
        await runtime.client(generation: 1).emitCast(
            .live([Self.presenceCast(hostID: "peer-b", sequence: 1)]), from: "peer-b")

        let task = Task { await node.dispatch(chat: Self.nodeOwnedChat()) }
        await runtime.sendSignal.waitUntilCount(1)
        while (await runtime.snapshotWithNodeState()).outstandingChatWaiters != 1 {
            await Task.yield()
        }
        let first = try #require(runtime.client(generation: 1).snapshot().sentCommands.last)
        guard case .chat(let requestID?) = first.kind else {
            Issue.record("Expected a start request")
            await node.stop()
            return
        }
        await runtime.client(generation: 1).emitChatStarted(
            WireChatStarted(
                requestID: requestID,
                error: HydrangeaDispatchRefusalClass.transientPrefix + "receiver is committing"),
            from: "peer-a")
        await runtime.sendSignal.waitUntilCount(2)
        while (await runtime.snapshotWithNodeState()).outstandingChatWaiters != 1 {
            await Task.yield()
        }
        await runtime.client(generation: 1).emitChatStarted(
            WireChatStarted(
                requestID: requestID,
                error: HydrangeaDispatchRefusalClass.transientPrefix + "receiver is committing"),
            from: "peer-a")

        guard case .parked(let recordID) = await task.value else {
            Issue.record("The non-terminal refusal should keep the request parked")
            await node.stop()
            return
        }
        let sent = runtime.client(generation: 1).snapshot().sentCommands.filter {
            if case .chat = $0.kind { return true }
            return false
        }
        #expect(sent.map(\.deviceID) == ["peer-a", "peer-a"])
        #expect(sent.compactMap {
            if case .chat(let id) = $0.kind { return id }
            return nil
        } == [requestID, requestID])
        let row = try #require(await store.snapshot().first { $0.id == recordID })
        #expect(row.assignedHostID == "peer-a")
        #expect(row.assignedStartRequest?.requestID == requestID)
        await node.stop()
    }

    @Test("An empty-success start reply remains ambiguous")
    func emptySuccessStartReplyIsNotTerminal() async throws {
        let store = InMemoryMeshDispatchStore()
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: .nodeTestInert,
            dispatchDelegate: FakeDispatchDelegate(dispatchStore: store))
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        runtime.client(generation: 1).emitPresence([
            PeerClient.PeerPresence(
                deviceID: "peer-a", label: "Peer A", connected: true,
                canAcknowledgeDispatch: true),
        ])
        while await node.diagnostics.clientSnapshot().peerCount != 1 { await Task.yield() }
        await runtime.client(generation: 1).emitCast(
            .live([Self.presenceCast(hostID: "peer-a", sequence: 1)]), from: "peer-a")

        let task = Task { await node.dispatch(chat: Self.nodeOwnedChat()) }
        await runtime.sendSignal.waitUntilCount(1)
        while (await runtime.snapshotWithNodeState()).outstandingChatWaiters != 1 {
            await Task.yield()
        }
        let first = try #require(runtime.client(generation: 1).snapshot().sentCommands.last)
        guard case .chat(let requestID?) = first.kind else {
            Issue.record("Expected a start request")
            await node.stop()
            return
        }
        // A success-shaped reply with no session id cannot prove that the start did not happen.
        await runtime.client(generation: 1).emitChatStarted(
            WireChatStarted(requestID: requestID), from: "peer-a")
        await runtime.sendSignal.waitUntilCount(2)
        while (await runtime.snapshotWithNodeState()).outstandingChatWaiters != 1 {
            await Task.yield()
        }
        await runtime.client(generation: 1).emitChatStarted(
            WireChatStarted(requestID: requestID), from: "peer-a")

        guard case .parked(let recordID) = await task.value else {
            Issue.record("The ambiguous empty-success reply should keep the request parked")
            await node.stop()
            return
        }
        let sent = runtime.client(generation: 1).snapshot().sentCommands.filter {
            if case .chat = $0.kind { return true }
            return false
        }
        #expect(sent.map(\.deviceID) == ["peer-a", "peer-a"])
        #expect(sent.compactMap {
            if case .chat(let id) = $0.kind { return id }
            return nil
        } == [requestID, requestID])
        let row = try #require(await store.snapshot().first { $0.id == recordID })
        #expect(row.assignedHostID == "peer-a")
        #expect(row.assignedStartRequest?.requestID == requestID)
        await node.stop()
    }

    @Test("Applied-pin evidence promotes only the exact pair to holder")
    func heldTierComesFromTheAppliedPinProof() async throws {
        let pin = Self.pin()
        let cache = HydrangeaAppliedPinPlacementCache()
        func head(_ pinned: HydrangeaPinnedHead) -> HydrangeaHead {
            HydrangeaHead(
                key: HydrangeaStreamKey(
                    projectUUID: pinned.projectUUID, stream: pinned.stream, sessionID: nil),
                manifestID: pinned.manifestID, ownerGeneration: pinned.ownerGeneration,
                snapshotSeq: pinned.snapshotSeq, ownerDeviceID: pinned.writerDeviceID,
                keyGeneration: pinned.keyGeneration)
        }
        let exact = HydrangeaAppliedProjectPin(
            projectID: Self.targetProjectID,
            sourceProjectUUID: pin.projectUUID,
            writerDeviceID: pin.history.writerDeviceID,
            historyManifestID: pin.history.manifestID,
            rootCheckoutManifestID: pin.rootCheckout.manifestID)
        await cache.ingest(
            HydrangeaHeadsReply(
                requestID: "proof", heads: [head(pin.history), head(pin.rootCheckout)],
                appliedProjectPins: [exact]),
            from: "peer-a", projectUUID: pin.projectUUID)
        let mismatched = HydrangeaAppliedProjectPin(
            projectID: Self.targetProjectID,
            sourceProjectUUID: pin.projectUUID,
            writerDeviceID: pin.history.writerDeviceID,
            historyManifestID: "other-history",
            rootCheckoutManifestID: pin.rootCheckout.manifestID)
        await cache.ingest(
            HydrangeaHeadsReply(requestID: "stale-proof", heads: [], appliedProjectPins: [mismatched]),
            from: "peer-b", projectUUID: pin.projectUUID)
        let states = await cache.states(for: pin, hostIDs: ["peer-a", "peer-b", "peer-c"])
        #expect(states["peer-a"] == .complete)
        #expect(states["peer-b"] == .incomplete)
        #expect(states["peer-c"] == .unknown)

        let card = RunnerPresence(
            hostName: "Peer A", kind: .mac, canRunAgents: true,
            acceptsMeshDispatch: true, activeSessionCount: 0, backends: [],
            projects: [Self.descriptor(id: Self.targetProjectID)], canCreateProjects: true,
            updatedAt: Date(timeIntervalSince1970: 1_704_164_645),
            canMaterializeProjects: true,
            decryptableProjectKeyGenerations: [HydrangeaDecryptableProjectKey(
                projectUUID: pin.projectUUID, generation: 1)])
        let picks = MeshDispatchScorer.rank(
            candidates: [MeshDispatchScorer.Candidate(
                hostID: "peer-a", presence: card, live: true,
                canAcknowledgeDispatch: true, welcomeCanMaterializeProjects: true,
                projectionHostIsReady: true, heldPinnedState: states["peer-a"] ?? .unknown)],
            project: Self.descriptor(), backend: nil,
            cloneURL: "https://example.test/repo.git", pin: pin)
        guard case .holder(let projectID) = try #require(picks.first).acquisition else {
            Issue.record("Exact applied-pin evidence should select the holder tier")
            return
        }
        #expect(projectID == Self.targetProjectID)
    }

    @Test("Shard residency comes from the same heads reply, with no applied proof needed")
    func shardResidencyIsReadFromTheHeadsReply() async throws {
        let pin = Self.pin()
        let cache = HydrangeaAppliedPinPlacementCache()
        func head(_ pinned: HydrangeaPinnedHead, seq: UInt64? = nil) -> HydrangeaHead {
            HydrangeaHead(
                key: HydrangeaStreamKey(
                    projectUUID: pinned.projectUUID, stream: pinned.stream, sessionID: nil),
                manifestID: seq == nil ? pinned.manifestID : "earlier-\(pinned.manifestID)",
                ownerGeneration: pinned.ownerGeneration,
                snapshotSeq: seq ?? pinned.snapshotSeq, ownerDeviceID: pinned.writerDeviceID,
                keyGeneration: pinned.keyGeneration)
        }
        let now = Date(timeIntervalSince1970: 1_704_164_645)
        // An All Copies mirror: the exact pinned heads in its store, nothing checked out.
        await cache.ingest(
            HydrangeaHeadsReply(
                requestID: "mirror", heads: [head(pin.history), head(pin.rootCheckout)]),
            from: "peer-mirror", projectUUID: pin.projectUUID, ingestedAt: now)
        // A replica one capture behind on the history lane.
        await cache.ingest(
            HydrangeaHeadsReply(requestID: "behind", heads: [head(pin.history, seq: 1)]),
            from: "peer-behind", projectUUID: pin.projectUUID, ingestedAt: now)
        // A stale reply proves nothing any more.
        await cache.ingest(
            HydrangeaHeadsReply(
                requestID: "stale", heads: [head(pin.history), head(pin.rootCheckout)]),
            from: "peer-stale", projectUUID: pin.projectUUID,
            ingestedAt: now.addingTimeInterval(-(30 + 1)))

        let hosts: Set<String> = ["peer-mirror", "peer-behind", "peer-stale", "peer-silent"]
        let residency = await cache.residencies(for: pin, hostIDs: hosts, now: now)
        #expect(residency["peer-mirror"] == .complete)
        #expect(residency["peer-behind"] == .partial)
        #expect(residency["peer-stale"] == .unknown)
        #expect(residency["peer-silent"] == .unknown)
        // Holding shards is not holding the project: no applied proof, so no holder tier.
        let held = await cache.states(for: pin, hostIDs: hosts, now: now)
        #expect(held["peer-mirror"] == .unknown)
    }

    @Test("Expired incomplete evidence is re-probed")
    func expiredIncompleteEvidenceReprobesToComplete() async throws {
        let pin = Self.pin()
        let cache = HydrangeaAppliedPinPlacementCache()
        func head(_ pinned: HydrangeaPinnedHead) -> HydrangeaHead {
            HydrangeaHead(
                key: HydrangeaStreamKey(
                    projectUUID: pinned.projectUUID, stream: pinned.stream, sessionID: nil),
                manifestID: pinned.manifestID, ownerGeneration: pinned.ownerGeneration,
                snapshotSeq: pinned.snapshotSeq, ownerDeviceID: pinned.writerDeviceID,
                keyGeneration: pinned.keyGeneration)
        }
        let incomplete = HydrangeaAppliedProjectPin(
            projectID: Self.targetProjectID,
            sourceProjectUUID: pin.projectUUID,
            writerDeviceID: pin.history.writerDeviceID,
            historyManifestID: "stale-history",
            rootCheckoutManifestID: pin.rootCheckout.manifestID)
        let now = Date(timeIntervalSince1970: 1_704_164_645)
        await cache.ingest(
            HydrangeaHeadsReply(
                requestID: "incomplete", heads: [], appliedProjectPins: [incomplete]),
            from: "peer-a", projectUUID: pin.projectUUID,
            ingestedAt: now.addingTimeInterval(-(30 + 1)))
        let expired = await cache.states(for: pin, hostIDs: ["peer-a"], now: now)
        #expect(expired["peer-a"] == .unknown)

        // This fresh reply models the bounded probe selected by the expired unknown state.
        let exact = HydrangeaAppliedProjectPin(
            projectID: Self.targetProjectID,
            sourceProjectUUID: pin.projectUUID,
            writerDeviceID: pin.history.writerDeviceID,
            historyManifestID: pin.history.manifestID,
            rootCheckoutManifestID: pin.rootCheckout.manifestID)
        await cache.ingest(
            HydrangeaHeadsReply(
                requestID: "complete",
                heads: [head(pin.history), head(pin.rootCheckout)],
                appliedProjectPins: [exact]),
            from: "peer-a", projectUUID: pin.projectUUID, ingestedAt: now)
        let reprobed = await cache.states(for: pin, hostIDs: ["peer-a"], now: now)
        #expect(reprobed["peer-a"] == .complete)
    }

    @Test("A sticky record replays its persisted request against its own host")
    func stickyRecordResumesWithoutRecaptureOrReranking() async throws {
        let clock = NodeTestClockProbe()
        let store = InMemoryMeshDispatchStore()
        let assigned = Self.assignedRecord(id: "sticky", hostID: "peer-a")
        try await store.enqueueMeshDispatch(assigned)
        let dispatch = FakeDispatchDelegate(dispatchStore: store)
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: .nodeTestInert,
            timeoutClock: clock,
            // A resume replays one start, so §4.2's five-minute first attempt is the only deadline
            // in play. It has to be probed rather than real: the send signal fires before the reply
            // waiter is registered, so a started event emitted off that signal alone can be dropped
            // and leave the resume sleeping out the whole budget.
            probedSleepDurations: [.seconds(HydrangeaNode.startBudgetSeconds)],
            dispatchDelegate: dispatch)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()

        // Committing the client kicks the node's own drain, and a drain that finds the dispatch
        // operation already held returns empty rather than queueing behind it. Retry until this is
        // the drain that takes the operation; that one then blocks on the start below.
        let task = Task { () -> [HydrangeaQueuedDispatchResolution] in
            for _ in 0..<10_000 {
                let resolved = await node.drainParkedDispatches(contexts: [
                    HydrangeaQueuedDispatchContext(recordID: "sticky", chat: Self.nodeOwnedChat())
                ])
                if !resolved.isEmpty { return resolved }
                if await store.snapshot().isEmpty { return resolved }
                await Task.yield()
            }
            return []
        }
        await runtime.sendSignal.waitUntilCount(1)
        // Sleeping on the start budget is the observable proof the reply waiter is in place.
        await clock.waitUntilSleeping(1)
        let persistedID = try #require(assigned.assignedStartRequest?.requestID)
        await runtime.client(generation: 1).emitChatStarted(
            WireChatStarted(
                requestID: persistedID,
                sessionID: SessionID(rawValue: "resumed-session")),
            from: "peer-a")

        let resolutions = await task.value
        #expect(resolutions.map(\.recordID) == ["sticky"])
        let landing = try #require(resolutions.first?.landing)
        #expect(landing.hostID == "peer-a")
        #expect(landing.sessionID == SessionID(rawValue: "resumed-session"))
        #expect(landing.acquisition == .held)
        #expect(!landing.cloned)
        // The capture barrier is for unassigned rows only: a row whose side effect may already
        // have happened must not have its request rebuilt out of today's project state.
        #expect(await dispatch.recordedRecaptureCount() == 0)
        let chats = runtime.client(generation: 1).snapshot().sentCommands.compactMap { command in
            if case .chat(let requestID) = command.kind { return requestID }
            return nil
        }
        #expect(chats == [persistedID])
        #expect(await store.snapshot().isEmpty)
        await clock.releaseAll()
        await node.stop()
    }

    @Test("Recapture decides whether an unassigned parked row is routed, held, or dropped")
    func recaptureGovernsEveryUnassignedDrain() async throws {
        func drainOnce(
            _ outcome: HydrangeaDispatchRecapture
        ) async throws -> (rows: [String], pins: [HydrangeaMaterializationPin?]) {
            let store = InMemoryMeshDispatchStore()
            try await store.enqueueMeshDispatch(Self.record(id: "parked"))
            let dispatch = FakeDispatchDelegate(dispatchStore: store, recapture: outcome)
            // Owner identity is what lets routing start at all; without it the attempt short-
            // circuits before the facts are gathered and the recapture would go unobserved.
            let owner = HydrangeaOwnerDeviceIDProvider()
            owner.install(Self.originID)
            let node = NodeTestRuntime(
                ownerDeviceIDProvider: owner, dispatchDelegate: dispatch
            ).makeNode(enabled: [])
            let resolutions = await node.drainParkedDispatches(contexts: [
                HydrangeaQueuedDispatchContext(recordID: "parked", chat: Self.nodeOwnedChat())
            ])
            #expect(resolutions.isEmpty)
            return (await store.snapshot().map(\.id), await dispatch.recordedPlacementFactsPins())
        }

        // Not ready yet — e.g. the capture barrier could not quiesce the project. The row keeps
        // its place in the queue and nothing is ranked against a stale pin.
        let later = try await drainOnce(.retryLater)
        #expect(later.rows == ["parked"])
        #expect(later.pins.isEmpty)

        // Terminally unroutable — the project is gone. The row is retired rather than retried
        // forever.
        let terminal = try await drainOnce(.terminal(reason: "project removed"))
        #expect(terminal.rows.isEmpty)
        #expect(terminal.pins.isEmpty)

        // Recaptured — routing sees the freshly captured pin, never the one parked with the row
        // (which is nil here, so a pin at all proves the recapture is what was used).
        let recaptured = try await drainOnce(
            .recaptured(Self.nodeOwnedChat(materializationPin: Self.pin())))
        #expect(recaptured.rows == ["parked"])
        #expect(recaptured.pins == [Self.pin()])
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

    private static func nodeOwnedChat(
        sshOverCloudflared: Bool? = nil,
        materializationPin: HydrangeaMaterializationPin? = nil
    ) -> HydrangeaChatDispatch {
        HydrangeaChatDispatch(
            projectID: projectID,
            projectName: "Demo",
            project: descriptor(),
            cloneURL: "https://example.test/repo.git",
            cloneBranch: "main",
            message: "run the suite",
            sshOverCloudflared: sshOverCloudflared,
            projectUUID: materializationPin?.projectUUID,
            headBranch: materializationPin?.headBranch,
            materializationPin: materializationPin,
            hasDurableHeads: materializationPin != nil)
    }

    /// Start `node` and make `peer-a` a live, Welcome-capable materializer whose presence card
    /// advertises `heldKey` custody, or none at all.
    private static func announceMaterializerPeer(
        on node: HydrangeaNode,
        runtime: NodeTestRuntime,
        heldKey: HydrangeaDecryptableProjectKey?
    ) async {
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        runtime.client(generation: 1).emitPresence([
            PeerClient.PeerPresence(
                deviceID: "peer-a", label: "Peer A", connected: true,
                canAcknowledgeDispatch: true, canMaterializeProjects: true),
        ])
        while await node.diagnostics.clientSnapshot().peerCount != 1 { await Task.yield() }
        let card = RunnerPresence(
            hostName: "Peer A", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, backends: [], projects: [], canCreateProjects: true,
            updatedAt: Date(timeIntervalSince1970: 1_704_164_645),
            canMaterializeProjects: true,
            decryptableProjectKeyGenerations: heldKey.map { [$0] } ?? [])
        await runtime.client(generation: 1).emitCast(
            .live([WireCast(
                originHostID: "peer-a", channel: MeshCastChannel.runnerPresence,
                castSeq: 1, mode: .state, key: "peer-a", typeID: RunnerPresence.typeID,
                payload: card.encodedCastPayload()!,
                sentAt: Date(timeIntervalSince1970: 1_704_164_645))]),
            from: "peer-a")
    }

    /// Wait for the `sends`th command to be awaiting a project reply and return its request ID.
    private static func nextProjectRequestID(
        runtime: NodeTestRuntime,
        sends: Int
    ) async throws -> String {
        await runtime.sendSignal.waitUntilCount(sends)
        while (await runtime.snapshotWithNodeState()).outstandingProjectWaiters != 1 {
            await Task.yield()
        }
        return try #require(
            runtime.client(generation: 1).snapshot().sentCommands.compactMap { command in
                if case .project(let requestID) = command.kind { return requestID }
                return nil
            }.last ?? nil)
    }

    /// Answer the start request sent as the `sends`th command with a started session.
    private static func landStart(runtime: NodeTestRuntime, sends: Int) async throws {
        await runtime.sendSignal.waitUntilCount(sends)
        while (await runtime.snapshotWithNodeState()).outstandingChatWaiters != 1 {
            await Task.yield()
        }
        let startID = try #require(
            runtime.client(generation: 1).snapshot().sentCommands.compactMap { command in
                if case .chat(let requestID) = command.kind { return requestID }
                return nil
            }.last ?? nil)
        await runtime.client(generation: 1).emitChatStarted(
            WireChatStarted(requestID: startID, sessionID: SessionID(rawValue: "landed-session")),
            from: "peer-a")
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

    /// The same parked row after an ambiguous start left it stuck to one host: the persisted
    /// start request is the only thing a resume is allowed to send.
    private static func assignedRecord(id: String, hostID: String) -> MeshDispatchRecord {
        let parked = record(id: id)
        return MeshDispatchRecord(
            id: parked.id,
            projectID: parked.projectID,
            message: parked.message,
            model: parked.model,
            effort: parked.effort,
            auto: parked.auto,
            createdAt: parked.createdAt,
            assignedHostID: hostID,
            assignedStartRequest: StartChatRequest(
                projectID: targetProjectID,
                message: parked.message,
                requestID: "\(id)-start-persisted",
                hydrangeaOriginDeviceID: originID),
            assignedAcquisition: .held,
            assignedIsCloudRunner: false)
    }

    static let pinProjectUUID = UUID(uuidString: "3F2504E0-4F89-41D3-9A0C-0305E82C3301")!

    static func pin(
        historyManifestID: String = "history-manifest",
        rootCheckoutManifestID: String = "root-manifest"
    ) -> HydrangeaMaterializationPin {
        HydrangeaMaterializationPin(
            sourceDeviceID: originID,
            projectUUID: pinProjectUUID,
            history: HydrangeaPinnedHead(
                projectUUID: pinProjectUUID,
                stream: .history,
                writerDeviceID: originID,
                manifestID: historyManifestID,
                ownerGeneration: 1,
                snapshotSeq: 7),
            rootCheckout: HydrangeaPinnedHead(
                projectUUID: pinProjectUUID,
                // The root-checkout lane rides the worktree-snapshot stream; slice 1 discriminates
                // the two lanes by writer, not by a fourth stream kind.
                stream: .worktreeSnapshot,
                writerDeviceID: originID,
                manifestID: rootCheckoutManifestID,
                ownerGeneration: 1,
                snapshotSeq: 4),
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: "tip-sha")],
            headBranch: "main",
            headTipSHA: "tip-sha")
    }

    static func materializeSource() -> WireHydrangeaMaterializeSource {
        WireHydrangeaMaterializeSource(
            project: descriptor(),
            pin: pin(),
            fallbackCloneURL: "https://example.test/repo.git",
            acquisitionRequestID: "materialize-request",
            sourceCandidates: [originID])
    }
}

private actor HydrangeaDispatchProgressProbe {
    private var values: [HydrangeaDispatchProgress] = []
    func record(_ value: HydrangeaDispatchProgress) { values.append(value) }
    func snapshot() -> [HydrangeaDispatchProgress] { values }
}

private actor AssignmentRejectingDispatchStore: MeshDispatchPersisting {
    private struct Rejected: Error {}
    private var records: [String: MeshDispatchRecord] = [:]
    private var rejected = 0

    func enqueueMeshDispatch(_ record: MeshDispatchRecord) async throws {
        guard record.assignedHostID == nil else {
            rejected += 1
            throw Rejected()
        }
        records[record.id] = record
    }

    func queuedMeshDispatches() async throws -> [MeshDispatchRecord] {
        records.values.sorted { $0.id < $1.id }
    }

    func removeMeshDispatch(id: String) async throws { records[id] = nil }

    func removeMeshDispatches(projectID: ProjectID) async throws {
        records = records.filter { $0.value.projectID != projectID }
    }

    func snapshot() -> [MeshDispatchRecord] { records.values.sorted { $0.id < $1.id } }
    func rejectedAssignmentCount() -> Int { rejected }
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
