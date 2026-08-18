import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
@testable import HydrangeaNode

enum NodeTestCorrelationKind: CaseIterable, Sendable {
    case chat
    case project
}

enum NodeTestSettlementOrder: CaseIterable, Sendable {
    case replyFirst
    case timeoutFirst
}

enum NodeTestCorrelatedOutcome: Sendable, Equatable {
    case chat(WireChatStarted)
    case project(WireProjectCreated)
}

enum NodeTestRequestResult: Sendable, Equatable {
    case success(NodeTestCorrelatedOutcome)
    case failure(HydrangeaRemoteRequestError)
    case unexpected(String)
}

@Suite("HydrangeaNode checkpoint-2b correlation gate")
struct HydrangeaNodeCorrelationRaceTests {
    @Test(
        "Gate C: reply versus timeout is first-writer-wins",
        arguments: NodeTestCorrelationKind.allCases,
        NodeTestSettlementOrder.allCases)
    func replyVersusTimeout(
        kind: NodeTestCorrelationKind,
        order: NodeTestSettlementOrder
    ) async throws {
        let fixture = await makeFixture()
        defer { fixture.events.cancel() }
        let completion = NodeTestCompletionProbe()
        let requestID = "reply-timeout-\(kind)"
        let task = requestTask(
            fixture: fixture,
            kind: kind,
            requestID: requestID,
            peerDeviceID: "peer-a",
            completion: completion)

        await fixture.runtime.sendSignal.waitUntilCount()
        await fixture.clock.waitUntilSleeping()
        try await assertInstallBeforeSend(fixture, kind: kind)

        switch order {
        case .replyFirst:
            await emit(
                kind: kind,
                requestID: requestID,
                from: "peer-a",
                runtime: fixture.runtime.client(generation: 1))
            await completion.waitUntilCompleted()
            await fixture.clock.waitUntilCancelled()
            await fixture.clock.releaseAll()
            #expect(await task.value == .success(outcome(kind: kind, requestID: requestID)))
            // The log is filled by the `node.events` consumer task, so the request can return
            // before the outcome is recorded. Wait for it the way `reusedIDAfterRestart` does —
            // the count still fails on a duplicate, only the absence race is removed.
            await fixture.eventLog.waitForDispatchOutcomes(1)
            #expect(await fixture.eventLog.dispatchOutcomes().count == 1)
            #expect(await fixture.clock.snapshot().cancelled == 1)
        case .timeoutFirst:
            await fixture.clock.releaseOne()
            await completion.waitUntilCompleted()
            await emit(
                kind: kind,
                requestID: requestID,
                from: "peer-a",
                runtime: fixture.runtime.client(generation: 1))
            #expect(await task.value == .failure(.timedOut))
            #expect(await fixture.eventLog.dispatchOutcomes().isEmpty)
            #expect(await fixture.clock.snapshot().completed == 1)
        }

        #expect(await completion.count() == 1)
        let settled = await fixture.runtime.snapshotWithNodeState()
        #expect(settled.outstandingChatWaiters == 0)
        #expect(settled.outstandingProjectWaiters == 0)
        #expect(await fixture.clock.snapshot().outstanding == 0)
        await fixture.node.stop()
    }

    @Test(
        "Gate C: stop settles once and a late old reply is ignored",
        arguments: NodeTestCorrelationKind.allCases)
    func replyVersusStop(kind: NodeTestCorrelationKind) async throws {
        let fixture = await makeFixture()
        defer { fixture.events.cancel() }
        let completion = NodeTestCompletionProbe()
        let requestID = "reply-stop-\(kind)"
        let task = requestTask(
            fixture: fixture,
            kind: kind,
            requestID: requestID,
            peerDeviceID: "peer-a",
            completion: completion)

        await fixture.runtime.sendSignal.waitUntilCount()
        await fixture.clock.waitUntilSleeping()
        try await assertInstallBeforeSend(fixture, kind: kind)
        await fixture.node.stop()
        await completion.waitUntilCompleted()
        await fixture.clock.waitUntilCancelled()

        #expect(await task.value == .failure(.meshOffline))
        await emit(
            kind: kind,
            requestID: requestID,
            from: "peer-a",
            runtime: fixture.runtime.client(generation: 1))
        #expect(await completion.count() == 1)
        #expect(await fixture.eventLog.dispatchOutcomes().isEmpty)
        let stopped = await fixture.runtime.snapshotWithNodeState()
        #expect(stopped.outstandingChatWaiters == 0)
        #expect(stopped.outstandingProjectWaiters == 0)
        #expect(await fixture.clock.snapshot().outstanding == 0)
    }

    @Test(
        "Gate C: a reused ID after restart is isolated by handler generation",
        arguments: NodeTestCorrelationKind.allCases)
    func reusedIDAfterRestart(kind: NodeTestCorrelationKind) async throws {
        let fixture = await makeFixture()
        defer { fixture.events.cancel() }
        let requestID = "restart-reuse-\(kind)"
        let oldCompletion = NodeTestCompletionProbe()
        let oldTask = requestTask(
            fixture: fixture,
            kind: kind,
            requestID: requestID,
            peerDeviceID: "peer-a",
            completion: oldCompletion)
        await fixture.runtime.sendSignal.waitUntilCount()
        await fixture.clock.waitUntilSleeping()

        await fixture.node.stop()
        #expect(await oldTask.value == .failure(.meshOffline))
        await fixture.node.start()
        await fixture.runtime.clientCommitSignal.waitUntilCount(2)

        let newCompletion = NodeTestCompletionProbe()
        let newTask = requestTask(
            fixture: fixture,
            kind: kind,
            requestID: requestID,
            peerDeviceID: "peer-a",
            completion: newCompletion)
        await fixture.runtime.sendSignal.waitUntilCount(2)
        await fixture.clock.waitUntilSleeping(2)
        await emit(
            kind: kind,
            requestID: requestID,
            from: "peer-a",
            runtime: fixture.runtime.client(generation: 1))

        #expect(await newCompletion.count() == 0)
        let afterOldReply = await fixture.runtime.snapshotWithNodeState()
        #expect(waiterCount(afterOldReply, kind: kind) == 1)

        await emit(
            kind: kind,
            requestID: requestID,
            from: "peer-a",
            runtime: fixture.runtime.client(generation: 2))
        #expect(await newTask.value == .success(outcome(kind: kind, requestID: requestID)))
        #expect(await newCompletion.count() == 1)
        await fixture.eventLog.waitForDispatchOutcomes(1)
        let outcomes = await fixture.eventLog.dispatchOutcomes()
        #expect(outcomes.count == 1)
        #expect(outcomeGeneration(outcomes.first) == 2)
        await fixture.node.stop()
    }

    @Test(
        "Gate C: a reply from the wrong authenticated peer is ignored",
        arguments: NodeTestCorrelationKind.allCases)
    func wrongPeerIgnored(kind: NodeTestCorrelationKind) async throws {
        let fixture = await makeFixture()
        defer { fixture.events.cancel() }
        let completion = NodeTestCompletionProbe()
        let requestID = "wrong-peer-\(kind)"
        let task = requestTask(
            fixture: fixture,
            kind: kind,
            requestID: requestID,
            peerDeviceID: "peer-a",
            completion: completion)
        await fixture.runtime.sendSignal.waitUntilCount()
        await fixture.clock.waitUntilSleeping()

        await emit(
            kind: kind,
            requestID: requestID,
            from: "peer-b",
            runtime: fixture.runtime.client(generation: 1))
        #expect(await completion.count() == 0)
        #expect(waiterCount(await fixture.runtime.snapshotWithNodeState(), kind: kind) == 1)

        await emit(
            kind: kind,
            requestID: requestID,
            from: "peer-a",
            runtime: fixture.runtime.client(generation: 1))
        #expect(await task.value == .success(outcome(kind: kind, requestID: requestID)))
        #expect(await completion.count() == 1)
        await fixture.node.stop()
    }

    @Test("Gate C: a nil project request ID is ignored")
    func nilProjectRequestIDIgnored() async throws {
        let fixture = await makeFixture()
        defer { fixture.events.cancel() }
        let completion = NodeTestCompletionProbe()
        let requestID = "nil-project-id"
        let task = requestTask(
            fixture: fixture,
            kind: .project,
            requestID: requestID,
            peerDeviceID: "peer-a",
            completion: completion)
        await fixture.runtime.sendSignal.waitUntilCount()
        await fixture.clock.waitUntilSleeping()

        await fixture.runtime.client(generation: 1).emitProjectCreated(
            WireProjectCreated(requestID: nil, projectID: ProjectID(rawValue: "ignored")),
            from: "peer-a")
        #expect(await completion.count() == 0)
        #expect((await fixture.runtime.snapshotWithNodeState()).outstandingProjectWaiters == 1)

        await emit(
            kind: .project,
            requestID: requestID,
            from: "peer-a",
            runtime: fixture.runtime.client(generation: 1))
        #expect(await task.value == .success(outcome(kind: .project, requestID: requestID)))
        await fixture.node.stop()
    }

    @Test(
        "Gate C: a simultaneous duplicate never replaces the first waiter",
        arguments: NodeTestCorrelationKind.allCases)
    func duplicateWaiterRejected(kind: NodeTestCorrelationKind) async throws {
        let fixture = await makeFixture()
        defer { fixture.events.cancel() }
        let requestID = "duplicate-\(kind)"
        let firstCompletion = NodeTestCompletionProbe()
        let first = requestTask(
            fixture: fixture,
            kind: kind,
            requestID: requestID,
            peerDeviceID: "peer-a",
            completion: firstCompletion)
        await fixture.runtime.sendSignal.waitUntilCount()
        await fixture.clock.waitUntilSleeping()

        let secondCompletion = NodeTestCompletionProbe()
        let second = requestTask(
            fixture: fixture,
            kind: kind,
            requestID: requestID,
            peerDeviceID: "peer-a",
            completion: secondCompletion)
        await secondCompletion.waitUntilCompleted()
        #expect(await second.value == .failure(.duplicateRequestID))
        #expect(fixture.runtime.client(generation: 1).snapshot().sentCommands.count == 1)
        #expect(waiterCount(await fixture.runtime.snapshotWithNodeState(), kind: kind) == 1)

        await emit(
            kind: kind,
            requestID: requestID,
            from: "peer-a",
            runtime: fixture.runtime.client(generation: 1))
        #expect(await first.value == .success(outcome(kind: kind, requestID: requestID)))
        #expect(await firstCompletion.count() == 1)
        await fixture.node.stop()
    }

    @Test(
        "Gate C: send failure settles immediately as mesh offline",
        arguments: NodeTestCorrelationKind.allCases)
    func sendFailure(kind: NodeTestCorrelationKind) async throws {
        let fixture = await makeFixture()
        defer { fixture.events.cancel() }
        fixture.runtime.setSendSucceeds(false)
        let completion = NodeTestCompletionProbe()
        let task = requestTask(
            fixture: fixture,
            kind: kind,
            requestID: "send-failure-\(kind)",
            peerDeviceID: "peer-a",
            completion: completion)
        await fixture.runtime.sendSignal.waitUntilCount()
        await completion.waitUntilCompleted()
        await fixture.clock.waitUntilCancelled()

        #expect(await task.value == .failure(.meshOffline))
        #expect(await completion.count() == 1)
        #expect(waiterCount(await fixture.runtime.snapshotWithNodeState(), kind: kind) == 0)
        #expect(await fixture.clock.snapshot().outstanding == 0)
        await fixture.node.stop()
    }

    @Test(
        "Gate C: an intentional same-generation retry accepts the late idempotent reply",
        arguments: NodeTestCorrelationKind.allCases)
    func sameGenerationRetry(kind: NodeTestCorrelationKind) async throws {
        let fixture = await makeFixture()
        defer { fixture.events.cancel() }
        let requestID = "same-generation-retry-\(kind)"
        let firstCompletion = NodeTestCompletionProbe()
        let first = requestTask(
            fixture: fixture,
            kind: kind,
            requestID: requestID,
            peerDeviceID: "peer-a",
            completion: firstCompletion)
        await fixture.runtime.sendSignal.waitUntilCount()
        await fixture.clock.waitUntilSleeping()
        await fixture.clock.releaseOne()
        #expect(await first.value == .failure(.timedOut))

        let retryCompletion = NodeTestCompletionProbe()
        let retry = requestTask(
            fixture: fixture,
            kind: kind,
            requestID: requestID,
            peerDeviceID: "peer-a",
            completion: retryCompletion)
        await fixture.runtime.sendSignal.waitUntilCount(2)
        await fixture.clock.waitUntilSleeping(2)
        await emit(
            kind: kind,
            requestID: requestID,
            from: "peer-a",
            runtime: fixture.runtime.client(generation: 1))

        #expect(await retry.value == .success(outcome(kind: kind, requestID: requestID)))
        #expect(await retryCompletion.count() == 1)
        #expect(fixture.runtime.client(generation: 1).snapshot().sentCommands.count == 2)
        #expect(waiterCount(await fixture.runtime.snapshotWithNodeState(), kind: kind) == 0)
        // Same consumer-task lag as the reply-first case above.
        await fixture.eventLog.waitForDispatchOutcomes(1)
        #expect(await fixture.eventLog.dispatchOutcomes().count == 1)
        await fixture.node.stop()
    }

    private func makeFixture() async -> Fixture {
        let clock = NodeTestClockProbe()
        let runtime = NodeTestRuntime(
            timeoutClock: clock,
            // The probe models the correlation deadline only — see `request(node:…)`'s
            // `HydrangeaRequestOptions(timeoutSeconds: 3_600)`. The node's background
            // maintenance timers stay on the real clock.
            probedSleepDurations: [.seconds(3_600)])
        let node = runtime.makeNode(enabled: [.tailnet])
        let eventLog = NodeTestEventLog()
        let events = Task {
            for await event in node.events { await eventLog.record(event) }
        }
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        return Fixture(
            runtime: runtime,
            node: node,
            clock: clock,
            eventLog: eventLog,
            events: events)
    }

    private func requestTask(
        fixture: Fixture,
        kind: NodeTestCorrelationKind,
        requestID: String,
        peerDeviceID: String,
        completion: NodeTestCompletionProbe
    ) -> Task<NodeTestRequestResult, Never> {
        Task {
            let result: NodeTestRequestResult
            do {
                result = .success(try await request(
                    node: fixture.node,
                    kind: kind,
                    requestID: requestID,
                    peerDeviceID: peerDeviceID))
            } catch let error as HydrangeaRemoteRequestError {
                result = .failure(error)
            } catch {
                result = .unexpected(String(describing: error))
            }
            await completion.record()
            return result
        }
    }

    private func request(
        node: HydrangeaNode,
        kind: NodeTestCorrelationKind,
        requestID: String,
        peerDeviceID: String
    ) async throws -> NodeTestCorrelatedOutcome {
        let options = HydrangeaRequestOptions(timeoutSeconds: 3_600)
        switch kind {
        case .chat:
            return .chat(try await node.startDispatchedChat(
                StartChatRequest(
                    projectID: ProjectID(rawValue: "project"),
                    message: "test",
                    requestID: requestID),
                on: peerDeviceID,
                options: options))
        case .project:
            return .project(try await node.createRemoteProject(
                WireCreateProjectRequest(
                    gitURL: "https://example.invalid/repo.git",
                    requestID: requestID),
                on: peerDeviceID,
                options: options))
        }
    }

    private func emit(
        kind: NodeTestCorrelationKind,
        requestID: String,
        from deviceID: String,
        runtime: NodeTestPeerClientRuntime
    ) async {
        switch kind {
        case .chat:
            await runtime.emitChatStarted(
                WireChatStarted(
                    requestID: requestID,
                    sessionID: SessionID(rawValue: "session-\(requestID)")),
                from: deviceID)
        case .project:
            await runtime.emitProjectCreated(
                WireProjectCreated(
                    requestID: requestID,
                    projectID: ProjectID(rawValue: "project-\(requestID)"),
                    name: "Project"),
                from: deviceID)
        }
    }

    private func outcome(
        kind: NodeTestCorrelationKind,
        requestID: String
    ) -> NodeTestCorrelatedOutcome {
        switch kind {
        case .chat:
            return .chat(WireChatStarted(
                requestID: requestID,
                sessionID: SessionID(rawValue: "session-\(requestID)")))
        case .project:
            return .project(WireProjectCreated(
                requestID: requestID,
                projectID: ProjectID(rawValue: "project-\(requestID)"),
                name: "Project"))
        }
    }

    private func assertInstallBeforeSend(
        _ fixture: Fixture,
        kind: NodeTestCorrelationKind
    ) async throws {
        let snapshot = fixture.runtime.client(generation: 1).snapshot()
        let sent = try #require(snapshot.sentCommands.last)
        switch kind {
        case .chat:
            #expect(sent.chatWaitersAtSend == 1)
            #expect(sent.projectWaitersAtSend == 0)
        case .project:
            #expect(sent.chatWaitersAtSend == 0)
            #expect(sent.projectWaitersAtSend == 1)
        }
    }

    private func waiterCount(
        _ snapshot: NodeTestRuntime.Snapshot,
        kind: NodeTestCorrelationKind
    ) -> Int {
        switch kind {
        case .chat: snapshot.outstandingChatWaiters
        case .project: snapshot.outstandingProjectWaiters
        }
    }

    private func outcomeGeneration(_ outcome: HydrangeaDispatchOutcome?) -> UInt64? {
        switch outcome {
        case .chatStarted(let generationID, _, _): generationID
        case .projectCreated(let generationID, _, _): generationID
        case nil: nil
        }
    }

    private struct Fixture: Sendable {
        let runtime: NodeTestRuntime
        let node: HydrangeaNode
        let clock: NodeTestClockProbe
        let eventLog: NodeTestEventLog
        let events: Task<Void, Never>
    }
}
