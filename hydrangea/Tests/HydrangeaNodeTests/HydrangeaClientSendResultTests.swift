import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
@testable import HydrangeaNode

/// Decision aa below the apps: the lease's two send calls (`sendCommand`, `respondRemoteApproval`)
/// reach the runtime through the node, which reports `.noSession` for a generation that is no
/// longer the committed one, and a runtime's own result otherwise. A correlated start whose send
/// was not `.sent` fails at once as mesh offline (see `HydrangeaNodeCorrelationRaceTests`'
/// send-failure gate), not at the request's timeout.
@Suite("HydrangeaNode send results")
struct HydrangeaClientSendResultTests {
    private func makeNode() async -> (NodeTestRuntime, HydrangeaNode) {
        let runtime = NodeTestRuntime(
            timeoutClock: NodeTestClockProbe(), probedSleepDurations: [.seconds(3_600)])
        let node = runtime.makeNode(enabled: [.tailnet])
        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        return (runtime, node)
    }

    @Test("sendCommand passes the runtime's result through and is no session for a stale generation")
    func sendCommandResults() async {
        let (runtime, node) = await makeNode()
        #expect(await node.sendCommand(.listSessions, to: "peer-a", generationID: 1) == .sent)
        runtime.setSendSucceeds(false)
        #expect(await node.sendCommand(.listSessions, to: "peer-a", generationID: 1) == .noSession)
        runtime.setSendSucceeds(true)
        // A generation that is not the committed one: nothing reaches any runtime.
        #expect(await node.sendCommand(.listSessions, to: "peer-a", generationID: 99) == .noSession)
        await node.stop()
    }

    @Test("a runtime's refusal passes through sendCommand and respondRemoteApproval unchanged")
    func refusalPassesThrough() async {
        let (runtime, node) = await makeNode()
        let id = ApprovalID(rawValue: "approval-deep")
        let client = runtime.client(generation: 1)

        client.setSendResult(.refused)
        #expect(await node.sendCommand(.listSessions, to: "peer-a", generationID: 1) == .refused)
        #expect(await node.respondRemoteApproval(
            id, .allow(updatedInput: nil), on: "peer-a", generationID: 1) == .refused)
        // A stale generation never reaches the runtime, so it is still no session, not refused.
        #expect(await node.sendCommand(.listSessions, to: "peer-a", generationID: 99) == .noSession)
        #expect(await node.respondRemoteApproval(
            id, .allow(updatedInput: nil), on: "peer-a", generationID: 99) == .noSession)

        // And the other two outcomes through the same seam, so a node that mapped everything to
        // one value would fail here.
        client.setSendResult(.noSession)
        #expect(await node.respondRemoteApproval(
            id, .allow(updatedInput: nil), on: "peer-a", generationID: 1) == .noSession)
        client.setSendResult(.sent)
        #expect(await node.sendCommand(.listSessions, to: "peer-a", generationID: 1) == .sent)
        await node.stop()
    }

    @Test("respondRemoteApproval is sent for the committed generation, no session for a stale one")
    func respondRemoteApprovalResults() async {
        let (_, node) = await makeNode()
        let id = ApprovalID(rawValue: "approval-1")
        #expect(await node.respondRemoteApproval(
            id, .allow(updatedInput: nil), on: "peer-a", generationID: 1) == .sent)
        #expect(await node.respondRemoteApproval(
            id, .allow(updatedInput: nil), on: "peer-a", generationID: 99) == .noSession)
        await node.stop()
    }

    // MARK: sendRemoteInput (typing into a chat that runs on another Mac)

    @Test("sendRemoteInput passes each of the runtime's three results through, and is no session for a stale generation")
    func sendRemoteInputResults() async {
        let (runtime, node) = await makeNode()
        let input = AgentInput(text: "hello")
        let sessionID = SessionID.generate()
        let client = runtime.client(generation: 1)

        // The harness default.
        #expect(await node.sendRemoteInput(
            input, to: sessionID, on: "peer-a", generationID: 1) == .sent)
        client.setSendResult(.refused)
        #expect(await node.sendRemoteInput(
            input, to: sessionID, on: "peer-a", generationID: 1) == .refused)
        client.setSendResult(.noSession)
        #expect(await node.sendRemoteInput(
            input, to: sessionID, on: "peer-a", generationID: 1) == .noSession)
        client.setSendResult(.sent)
        #expect(await node.sendRemoteInput(
            input, to: sessionID, on: "peer-a", generationID: 1) == .sent)
        // A generation that is not the committed one never reaches the runtime, so it is no
        // session even when the runtime would have said sent or refused.
        #expect(await node.sendRemoteInput(
            input, to: sessionID, on: "peer-a", generationID: 99) == .noSession)
        client.setSendResult(.refused)
        #expect(await node.sendRemoteInput(
            input, to: sessionID, on: "peer-a", generationID: 99) == .noSession)
        await node.stop()
    }

    @Test("the lease's sendRemoteInput answers what the node answers for its generation")
    func leaseSendRemoteInputResults() async {
        let (runtime, node) = await makeNode()
        let input = AgentInput(text: "hello")
        let sessionID = SessionID.generate()
        let client = runtime.client(generation: 1)
        let current = HydrangeaNodeClientLease(generationID: 1, node: node)
        let stale = HydrangeaNodeClientLease(generationID: 99, node: node)

        #expect(await current.sendRemoteInput(input, to: sessionID, on: "peer-a") == .sent)
        client.setSendResult(.refused)
        #expect(await current.sendRemoteInput(input, to: sessionID, on: "peer-a") == .refused)
        client.setSendResult(.noSession)
        #expect(await current.sendRemoteInput(input, to: sessionID, on: "peer-a") == .noSession)
        // A retired generation is no session whatever the runtime would say.
        client.setSendResult(.sent)
        #expect(await stale.sendRemoteInput(input, to: sessionID, on: "peer-a") == .noSession)
        await node.stop()
    }
}
