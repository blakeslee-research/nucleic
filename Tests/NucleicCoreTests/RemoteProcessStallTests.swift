import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaNode

@testable import NucleicCore

/// A chat that runs on a peer Mac shows the same "command looks hung" card as a local one. There's
/// no extra channel behind that: the owner raises the alert as a visible note and closes it out
/// with a second note carrying the same id, so the live set is a fold over the mirrored transcript.
/// These pin the fold, and the capability plumb the card's buttons are gated on.
@MainActor
@Suite("Remote process stalls", .serialized, .isolatedContainerSettings)
struct RemoteProcessStallTests {
    private func note(_ seq: UInt64, _ stall: ProcessStallNote) -> AgentEvent {
        AgentEvent(
            sessionID: SessionID(rawValue: "s-stall"), seq: seq,
            at: Date(timeIntervalSince1970: 1_704_067_200 + Double(seq)),
            backend: .claudeCode, nativeType: nil,
            kind: .note(NoteEvent(text: "…", processStall: stall)))
    }

    private func alert(_ id: String) -> ProcessStallNote {
        ProcessStallNote(id: id, label: "swift test", pidCount: 3, idleSeconds: 600)
    }

    private func resolved(_ id: String, _ how: String) -> ProcessStallNote {
        ProcessStallNote(
            id: id, label: "swift test", pidCount: 3, idleSeconds: 600, resolution: how)
    }

    @Test func theFoldKeepsUnresolvedAlertsInTheOrderTheyWereRaised() {
        let events = [
            note(1, alert("a")),
            note(2, alert("b")),
            note(3, alert("c")),
            note(4, resolved("b", "killed")),
        ]
        #expect(AppStore.liveStalls(in: events).map(\.id) == ["a", "c"])
    }

    /// The resolution note is what retires the card — the same event the owner's own UI retires on.
    @Test func aResolvedAlertLeaves() {
        let events = [note(1, alert("a")), note(2, resolved("a", "exited"))]
        #expect(AppStore.liveStalls(in: events).isEmpty)
    }

    /// A command that wedges twice in one chat reuses nothing: the second alert is a new id, and a
    /// re-raised id (a resumed command going quiet again) lands at the back rather than being
    /// swallowed by the earlier, already-resolved one.
    @Test func aReRaisedAlertComesBack() {
        let events = [
            note(1, alert("a")),
            note(2, alert("b")),
            note(3, resolved("a", "resumed")),
            note(4, alert("a")),
        ]
        #expect(AppStore.liveStalls(in: events).map(\.id) == ["b", "a"])
    }

    /// A resolution with no preceding alert (the viewer joined mid-chat, or the mirror's window
    /// starts after the raise) must not resurrect a card out of the closing half.
    @Test func aLoneResolutionRaisesNothing() {
        #expect(AppStore.liveStalls(in: [note(1, resolved("a", "killed"))]).isEmpty)
    }

    /// Notes that aren't alerts are the overwhelming majority of a transcript.
    @Test func ordinaryNotesAreIgnored() {
        let plain = AgentEvent(
            sessionID: SessionID(rawValue: "s-stall"), seq: 1,
            at: Date(timeIntervalSince1970: 1_704_067_200),
            backend: .claudeCode, nativeType: nil,
            kind: .note(NoteEvent(text: "Switched to branch main")))
        #expect(AppStore.liveStalls(in: [plain, note(2, alert("a"))]).map(\.id) == ["a"])
    }

    /// The node owns the presence stream and the app folds its snapshot back into `meshPeers`, so a
    /// capability dropped in that fold reads as "the peer can't do it" everywhere — which is what
    /// silently pushed every remote start onto the legacy `startChat` arm. Both per-peer verb flags
    /// have to survive the round trip.
    @Test func theNodePeerFoldKeepsTheVerbCapabilities() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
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

        await store.foldHydrangeaPeerSnapshot(HydrangeaPeerSnapshot(
            generationID: 1, sequence: 1,
            peers: [MeshPeer(
                deviceID: "peer-stall", label: "Studio", kind: .mac, connected: true,
                canStartChatDirect: true, canResolveProcessStall: true)]))

        let peer = try #require(store.meshPeers.first)
        #expect(peer.canStartChatDirect)
        #expect(peer.canResolveProcessStall)
    }
}
