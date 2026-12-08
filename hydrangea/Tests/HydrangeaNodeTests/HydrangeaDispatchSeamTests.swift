import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaContinuity

@testable import HydrangeaNode

@Suite("HydrangeaNode dispatch seam")
struct HydrangeaDispatchSeamTests {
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

