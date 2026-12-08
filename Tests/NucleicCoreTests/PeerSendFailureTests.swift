import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh

@testable import NucleicCore

/// Decision aa on the Mac: an approval answer (or a command) to a peer Mac that was not sent says
/// why in `lastError` — not connected, or could not be sent as it is — instead of the old generic
/// "isn't reachable" (or, for the lease's approval call, nothing at all). And the card of an answer
/// that was not sent stays pending.
@MainActor
@Suite("Peer send failure", .serialized, .isolatedContainerSettings)
struct PeerSendFailureTests {
    private func makeStore(_ repo: GitTestRepo) throws -> AppStore {
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: { tick }),
            transcriptsDir: URL(fileURLWithPath: (repo.container as NSString)
                .appendingPathComponent("transcripts")),
            now: { tick }
        ) { _ in
            ScriptedBackend { emitter, _ in
                emitter.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        store.setMeshPeersForTesting([
            PeerClient.PeerPresence(
                deviceID: "peer-mac", label: "Studio", kind: .mac, connected: true,
                transport: .lan, remotePeers: [], sessions: [], appFacets: nil)
        ])
        return store
    }

    private actor Sent {
        private(set) var messages: [ClientMsg] = []
        func record(_ message: ClientMsg) { messages.append(message) }
    }

    private func summary() -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID.generate(), projectID: ProjectID.generate().rawValue,
            projectName: "demo", backend: .claudeCode, status: .awaitingInput,
            title: "peer chat", branch: "nucleic/brave-otter", lastSeq: 0, diffStat: nil,
            updatedAt: Date())
    }

    private func approval(for sessionID: SessionID) -> ApprovalRequest {
        ApprovalRequest(
            id: Self.approvalID, sessionID: sessionID, toolCallID: "t1", toolName: "Write",
            input: .object(["path": .string("a.txt")]), title: "Write a.txt", risk: .write,
            createdAt: Date(timeIntervalSince1970: 1_704_067_200))
    }

    /// A store with the peer's chat open and one of its approvals showing.
    private func storeWithOpenPeerApproval(_ repo: GitTestRepo) throws -> AppStore {
        let store = try makeStore(repo)
        let chat = summary()
        store.openRemoteSession(chat, on: "peer-mac")
        #expect(store.openHostID == "peer-mac")
        store.appendOpenApprovalForTesting(approval(for: chat.sessionID))
        store.lastError = nil
        return store
    }

    private static let approvalID = ApprovalID(rawValue: "approval-1")
    private static let unsentAnswer = "This Mac isn’t connected to Studio right now, so your answer "
        + "wasn’t sent. The approval is still waiting."
    private static let refusedAnswer = "Your answer couldn’t be sent to Studio as it is. It has to be "
        + "answered on Studio itself; the approval is still waiting."

    // MARK: The router

    // MARK: Answering from the open peer chat

    @Test func anAnswerThatWasNotSentLeavesTheApprovalPendingBesideTheReason() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = try storeWithOpenPeerApproval(repo)
        try #require(store.openApprovals.map(\.id) == [Self.approvalID])

        let sent = Sent()
        store.projectionPeerCommandSender = { message, _ in
            await sent.record(message)
            return .refused
        }
        await store.respondToOpenApproval(Self.approvalID, .allow(updatedInput: nil))
        #expect(await sent.messages.count == 1)
        #expect(store.lastError == Self.refusedAnswer)
        #expect(store.openApprovals.map(\.id) == [Self.approvalID], "a refused answer stays pending")
        #expect(store.answeredApprovalIDsForTesting.isEmpty)

        store.lastError = nil
        store.projectionPeerCommandSender = { _, _ in .noSession }
        await store.respondToOpenApproval(Self.approvalID, .allow(updatedInput: nil))
        #expect(store.lastError == Self.unsentAnswer)
        #expect(store.openApprovals.map(\.id) == [Self.approvalID], "an unsent answer stays pending")
        #expect(store.answeredApprovalIDsForTesting.isEmpty)
    }

    @Test func anApprovalResolvedDuringTheSendDoesNotLeaveItsIdInTheAnsweredSet() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = try storeWithOpenPeerApproval(repo)
        try #require(store.openApprovals.map(\.id) == [Self.approvalID])

        // The owner's `approvalResolved` arrives while the answer is on its way: the stream
        // handler removes the card and clears the id. The stream is not reachable here (no node
        // lease), so the same state is reached by leaving the chat, which also empties the strip.
        store.projectionPeerCommandSender = { _, _ in
            store.openSessionID = nil
            return .sent
        }
        await store.respondToOpenApproval(Self.approvalID, .allow(updatedInput: nil))
        #expect(store.openApprovals.isEmpty)
        #expect(store.answeredApprovalIDsForTesting.isEmpty,
            "an id marked after the card was already gone would stay for ever")
    }

    // MARK: Typing into a chat that runs on another Mac (`sendToOpenSession`)

    // There is no node client lease in these stores, and no seam to make the SDK answer
    // `.refused`: the unsent case is `.noSession`. The wording for `.refused` and the SDK's three
    // results are covered by `PeerSendFailureMessageTests` and the hydrangea send-result tests.

}
