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

    /// A gate a fake sender parks on, so a send can be held in flight while the test acts.
    private actor Gate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            isOpen = true
            let parked = waiters
            waiters = []
            for waiter in parked { waiter.resume() }
        }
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

    @Test func anApprovalAnswerThatWasNotSentSaysWhyThroughTheRouter() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = try makeStore(repo)
        let router = store.ownerRouter

        store.projectionPeerCommandSender = { _, _ in .noSession }
        let unsent = await router.respondToApproval(
            Self.approvalID, .allow(updatedInput: nil), on: "peer-mac", by: "me")
        #expect(unsent == .unreachable(hostID: "peer-mac"))
        #expect(store.lastError == Self.unsentAnswer)

        store.lastError = nil
        store.projectionPeerCommandSender = { _, _ in .refused }
        let refused = await router.respondToApproval(
            Self.approvalID, .allow(updatedInput: nil), on: "peer-mac", by: "me")
        #expect(refused == .unreachable(hostID: "peer-mac"))
        #expect(store.lastError == Self.refusedAnswer)

        store.lastError = nil
        store.projectionPeerCommandSender = { _, _ in .sent }
        let sent = await router.respondToApproval(
            Self.approvalID, .allow(updatedInput: nil), on: "peer-mac", by: "me")
        #expect(sent == .sent(hostID: "peer-mac"))
        #expect(store.lastError == nil)
    }

    @Test func aCommandThatWasNotSentSaysWhyAndIsNotCalledAnApprovalAnswer() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = try makeStore(repo)

        store.projectionPeerCommandSender = { _, _ in .noSession }
        let outcome = await store.ownerRouter.send(.listSessions, to: "peer-mac", converge: false)
        #expect(outcome == .unreachable(hostID: "peer-mac"))
        #expect(store.lastError
            == "This Mac isn’t connected to Studio right now, so nothing was sent.")

        store.projectionPeerCommandSender = { _, _ in .refused }
        _ = await store.ownerRouter.send(.listSessions, to: "peer-mac", converge: false)
        #expect(store.lastError
            == "That couldn’t be sent to Studio as it is. Nothing was changed.")
    }

    @Test func aHostNamedByNothingIsTheOtherMacNotItsIdPrefix() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = try makeStore(repo)

        store.projectionPeerCommandSender = { _, _ in .noSession }
        _ = await store.ownerRouter.send(.listSessions, to: "3fa9c1e2d4b5a697", converge: false)
        #expect(store.lastError
            == "This Mac isn’t connected to the other Mac right now, so nothing was sent.")
    }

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

    @Test func anAnswerThatWasSentRetiresTheApproval() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = try storeWithOpenPeerApproval(repo)
        try #require(store.openApprovals.map(\.id) == [Self.approvalID])

        store.projectionPeerCommandSender = { _, _ in .sent }
        await store.respondToOpenApproval(Self.approvalID, .allow(updatedInput: nil))
        #expect(store.lastError == nil)
        #expect(store.openApprovals.isEmpty)
        #expect(store.answeredApprovalIDsForTesting == [Self.approvalID])
    }

    @Test func answeringThroughTheLeaseWithNoMeshSaysTheDeviceIsNotConnected() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = try storeWithOpenPeerApproval(repo)

        // No node client lease in this store: nothing can be sent, and the answer used to vanish
        // without a word.
        try await store.respondToApproval(Self.approvalID, .allow(updatedInput: nil), by: "me")
        #expect(store.lastError == Self.unsentAnswer)
        #expect(store.openApprovals.map(\.id) == [Self.approvalID])
        #expect(store.answeredApprovalIDsForTesting.isEmpty)
    }

    @Test func aSecondClickWhileTheAnswerIsBeingSentSendsNothing() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = try storeWithOpenPeerApproval(repo)

        let sent = Sent()
        let gate = Gate()
        store.projectionPeerCommandSender = { message, _ in
            await sent.record(message)
            await gate.wait()
            return .sent
        }
        let first = Task { await store.respondToOpenApproval(Self.approvalID, .allow(updatedInput: nil)) }
        // Wait (bounded) until the first answer is parked in the sender.
        var polls = 0
        while await sent.messages.isEmpty, polls < 200 {
            try await Task.sleep(for: .milliseconds(10))
            polls += 1
        }
        #expect(await sent.messages.count == 1)

        // Deny on the same card while Allow is in flight. Without the guard this reaches the
        // sender too, so give it a bounded chance to.
        let second = Task { await store.respondToOpenApproval(Self.approvalID, .deny(reason: nil)) }
        polls = 0
        while await sent.messages.count < 2, polls < 30 {
            try await Task.sleep(for: .milliseconds(10))
            polls += 1
        }
        await gate.release()
        await first.value
        await second.value

        let messages = await sent.messages
        #expect(messages.count == 1, "one answer per approval")
        if case .approvalRespond(_, let decision)? = messages.first {
            #expect(decision == .allow(updatedInput: nil), "the first click is the one that counts")
        } else {
            Issue.record("expected the approval answer, got \(String(describing: messages.first))")
        }

        // Once the send has finished the card is free again: a later answer is sent.
        store.projectionPeerCommandSender = { message, _ in
            await sent.record(message)
            return .sent
        }
        await store.respondToOpenApproval(Self.approvalID, .allow(updatedInput: nil))
        #expect(await sent.messages.count == 2)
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

    private static let unsentMessage =
        "This Mac isn’t connected to Studio right now, so your message wasn’t sent."

    // There is no node client lease in these stores, and no seam to make the SDK answer
    // `.refused`: the unsent case is `.noSession`. The wording for `.refused` and the SDK's three
    // results are covered by `PeerSendFailureMessageTests` and the hydrangea send-result tests.

    @Test func aTypedMessageThatWasNotSentSaysWhyAndTellsTheCallerToKeepTheText() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = try makeStore(repo)
        store.openRemoteSession(summary(), on: "peer-mac")
        #expect(store.openHostID == "peer-mac")
        store.lastError = nil

        // The composer has already been cleared when this runs; `false` is what makes it put the
        // text back.
        let kept = await store.sendToOpenSession("  fix the build  ")
        #expect(kept == false)
        #expect(store.lastError == Self.unsentMessage)
    }

    @Test func aTypedMessageToAHostNamedByNothingSaysTheOtherMac() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = try makeStore(repo)
        store.setMeshPeersForTesting([])
        store.openRemoteSession(summary(), on: "3fa9c1e2aabbccdd")
        store.lastError = nil

        #expect(await store.sendToOpenSession("hello") == false)
        #expect(store.lastError
            == "This Mac isn’t connected to the other Mac right now, so your message wasn’t sent.")
    }

    @Test func aBlankTypedMessageToAPeerChatSendsNothingAndSaysNothing() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = try makeStore(repo)
        store.openRemoteSession(summary(), on: "peer-mac")
        store.lastError = nil

        // Nothing to send is not a failed send: the caller has nothing to restore.
        #expect(await store.sendToOpenSession("  \n ") == true)
        #expect(store.lastError == nil)
    }

    @Test func aTypedMessageDoesNotDisturbAnApprovalOrTheOpenChat() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = try storeWithOpenPeerApproval(repo)

        #expect(await store.sendToOpenSession("hello") == false)
        #expect(store.openHostID == "peer-mac")
        #expect(store.openApprovals.map(\.id) == [Self.approvalID])
        #expect(store.answeredApprovalIDsForTesting.isEmpty)
    }
}
