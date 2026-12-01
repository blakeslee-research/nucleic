// H3 landing 1, round 6f, W5 (.orchestra-notes/h3-6f-w5.md), findings RC-1 and RC-8 (H3-D135): a peer's Codex rollout may
// replace a local file only when this device's own row is the tombstone of a session moved to that very peer (a standby
// placement no longer asks this rule: round 6g, RD6f-8, it replaces only a path this process placed for that session); a
// resume keeps a rollout path only when this transfer placed that thread's rollout. Pure
// functions and a registry instance of the test's own: no process-wide state, no file, no store.
#if !os(Windows)
import Foundation
import HydrangeaProtocol
import HydrangeaTransfer
import Testing

@testable import NucleicCore

@Suite("H3 round 6f (W5): Codex rollouts replaced and kept only for this transfer's own session")
struct CodexTransferPathRoundSixFTests {
    private static let thread = "01a11dc6-5adf-7b42-be22-7ed16e3e3521"
    private static let otherThread = "9f8e7d6c-5b4a-4392-8170-0a1b2c3d4e5f"
    private static let honest = "sessions/2026/10/08/rollout-2026-10-08T23-08-21-\(thread).jsonl"
    private static let peer = "peer-device-a"
    private static let otherPeer = "peer-device-b"

    // MARK: RC-1

    /// RC-1 (C-18's case): a peer names the id and thread of a session that LIVES here (its row has no tombstone). The
    /// predicate of round 6e allowed the replacement (the row records that very thread); a live local session's rollout is
    /// never replaced now. Fails with the `movedToDeviceID` condition dropped.
    @Test func aLiveLocalSessionIsNeverReplaced() {
        #expect(!AppStore.mayReplaceCodexRollout(
            threadID: Self.thread, localBackendSessionID: Self.thread, localMovedToDeviceID: nil,
            offeringDeviceID: Self.peer))
        // The same row, moved away to another peer than the one offering it now: not replaced either.
        #expect(!AppStore.mayReplaceCodexRollout(
            threadID: Self.thread, localBackendSessionID: Self.thread, localMovedToDeviceID: Self.otherPeer,
            offeringDeviceID: Self.peer))
    }

    /// The one case that replaces: the row is the tombstone of a session moved to the very peer offering it back, and it
    /// records that thread (ASCII case folded). Everything else refuses: another thread, no row, no backend session, no
    /// offering peer, an empty id, and ids that differ only in their Unicode form (bytes).
    @Test func onlyATombstoneMovedToTheOfferingPeerAllowsAReplacement() {
        #expect(AppStore.mayReplaceCodexRollout(
            threadID: Self.thread, localBackendSessionID: Self.thread, localMovedToDeviceID: Self.peer,
            offeringDeviceID: Self.peer))
        #expect(AppStore.mayReplaceCodexRollout(
            threadID: Self.thread, localBackendSessionID: Self.thread.uppercased(), localMovedToDeviceID: Self.peer,
            offeringDeviceID: Self.peer))
        #expect(!AppStore.mayReplaceCodexRollout(
            threadID: Self.thread, localBackendSessionID: Self.otherThread, localMovedToDeviceID: Self.peer,
            offeringDeviceID: Self.peer))
        #expect(!AppStore.mayReplaceCodexRollout(
            threadID: Self.thread, localBackendSessionID: nil, localMovedToDeviceID: Self.peer,
            offeringDeviceID: Self.peer))
        #expect(!AppStore.mayReplaceCodexRollout(
            threadID: Self.thread, localBackendSessionID: Self.thread, localMovedToDeviceID: Self.peer,
            offeringDeviceID: nil))
        #expect(!AppStore.mayReplaceCodexRollout(
            threadID: Self.thread, localBackendSessionID: Self.thread, localMovedToDeviceID: "", offeringDeviceID: ""))
        #expect(!AppStore.mayReplaceCodexRollout(
            threadID: Self.thread, localBackendSessionID: Self.thread, localMovedToDeviceID: "peer-\u{E9}",
            offeringDeviceID: "peer-e\u{301}"))
    }

    // MARK: RC-8

    private func checkpoint(relative: String?, thread: String = thread) -> AgentStepCheckpoint {
        AgentStepCheckpoint(
            sessionID: SessionID(rawValue: "s"), backend: .codex,
            turn: .init(turnIndex: 1, nativeTurnID: "turn-1"), stepIndex: 1,
            native: .init(
                backendSessionID: thread, relativePath: relative, byteLength: 9, sha256: nil,
                boundary: .codexFunctionCallOutput(callID: "call_1")),
            pendingToolCall: nil, pendingApprovals: [],
            worktree: .init(path: "/wt", branch: nil, headCommit: nil, uncommittedDigest: nil),
            resume: .init(model: nil, effort: nil, autoApprove: false, sandbox: nil),
            createdAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    /// RC-8: a CONSISTENT peer (record, checkpoint and path all name the same thread, which is another session's that lives
    /// here) whose transfer placed no rollout. The path is dropped, so the resume reads no file of that other session.
    /// Fails with `?? true` and the controller's id back (the controller's id came from the peer's record, so it agreed).
    @Test func aCheckpointPathIsKeptOnlyWhenThisTransferPlacedIt() {
        let consistent = checkpoint(relative: Self.honest)
        let placed = CodexPlacedRollouts()
        // Nothing placed for this transfer: no thread to compare with, the path goes.
        let nothing = placed.take(transferID: "transfer-1")
        #expect(nothing == nil)
        #expect(AppStore.localized(consistent, nativeTranscriptPath: nil, arrivingBackendSessionID: nothing)
            .native.relativePath == nil)
        // This transfer placed that thread's rollout: the path is kept.
        placed.record(transferID: "transfer-1", threadID: Self.thread)
        let mine = placed.take(transferID: "transfer-1")
        #expect(mine == Self.thread)
        #expect(AppStore.localized(consistent, nativeTranscriptPath: nil, arrivingBackendSessionID: mine) == consistent)
        // Another thread placed by this transfer does not keep it.
        #expect(AppStore.localized(consistent, nativeTranscriptPath: nil, arrivingBackendSessionID: Self.otherThread)
            .native.relativePath == nil)
        // A checkpoint without a path is unchanged.
        let none = checkpoint(relative: nil)
        #expect(AppStore.localized(none, nativeTranscriptPath: nil) == none)
    }

    /// The registry: taken once, per transfer, bounded (oldest dropped), a later record of one transfer replaces its own.
    @Test func theRegistryIsTakenOnceAndBounded() {
        let placed = CodexPlacedRollouts()
        placed.record(transferID: "a", threadID: Self.thread)
        placed.record(transferID: "b", threadID: Self.otherThread)
        #expect(placed.take(transferID: "a") == Self.thread)
        #expect(placed.take(transferID: "a") == nil)
        placed.record(transferID: "b", threadID: Self.thread)
        #expect(placed.count == 1)
        #expect(placed.take(transferID: "b") == Self.thread)
        for index in 0..<(CodexPlacedRollouts.limit + 5) {
            placed.record(transferID: "t\(index)", threadID: Self.thread)
        }
        #expect(placed.count == CodexPlacedRollouts.limit)
        #expect(placed.take(transferID: "t0") == nil)
        #expect(placed.take(transferID: "t\(CodexPlacedRollouts.limit + 4)") == Self.thread)
    }
}
#endif
