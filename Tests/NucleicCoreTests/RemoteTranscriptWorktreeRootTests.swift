import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh

@testable import NucleicCore

/// The same chat has to read the same on every Mac. Its tool cards shorten file paths against the
/// chat's worktree, and a peer-owned chat's `Session.worktreePath` is nil on purpose (nothing local
/// may act on an owner-host path), so before `openTranscriptWorktreeRoot` the owner showed
/// `Sources/App/Store.swift` while every other Mac showed a bare `Store.swift`.
@MainActor
@Suite("Remote transcript worktree root", .serialized, .isolatedContainerSettings)
struct RemoteTranscriptWorktreeRootTests {
    private let ownerWorktree = "/Users/owner/.nucleic/worktrees/demo/brave-otter"

    private func makeStore(_ repo: GitTestRepo) throws -> AppStore {
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        return AppStore(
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
    }

    private func summary(worktreePath: String?) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID.generate(), projectID: ProjectID.generate().rawValue,
            projectName: "demo", backend: .claudeCode, status: .awaitingInput,
            title: "peer chat", branch: "nucleic/brave-otter", lastSeq: 0, diffStat: nil,
            updatedAt: Date(), worktreePath: worktreePath)
    }

    /// The owner already sends its worktree path on the wire; the viewer renders against it while
    /// the `Session` that local actions read stays without one.
    @Test func aPeerChatRendersAgainstTheOwnersWorktree() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = try makeStore(repo)

        store.openRemoteSession(summary(worktreePath: ownerWorktree), on: "peer-mac")

        #expect(store.openHostID == "peer-mac")
        #expect(store.openTranscriptWorktreeRoot == ownerWorktree)
        #expect(store.openSession?.worktreePath == nil)
        let detail = SessionActivity.detail(
            forTool: "Edit",
            input: .object(["file_path": .string(ownerWorktree + "/Sources/App/Store.swift")]),
            relativeTo: store.openTranscriptWorktreeRoot)
        #expect(detail == "Sources/App/Store.swift")
    }

    /// Switching away must not leak one peer chat's root into the next selection.
    @Test func theRootDoesNotOutliveItsSelection() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = try makeStore(repo)

        store.openRemoteSession(summary(worktreePath: ownerWorktree), on: "peer-mac")
        store.openRemoteSession(summary(worktreePath: nil), on: "peer-mac")

        #expect(store.openTranscriptWorktreeRoot == nil)
    }

    /// An owner that predates the summary field, or a row opened from the offline cache, still has
    /// the run's launch directory in the transcript.
    @Test func theTranscriptsLaunchDirectoryIsTheFallback() {
        let sessionID = SessionID(rawValue: "s-root")
        func event(_ seq: UInt64, _ kind: AgentEvent.Kind) -> AgentEvent {
            AgentEvent(
                sessionID: sessionID, seq: seq,
                at: Date(timeIntervalSince1970: 1_704_067_200 + Double(seq)),
                backend: .claudeCode, nativeType: nil, kind: kind)
        }
        let events = [
            event(1, .userText(TextChunk(messageID: "u", text: "go", isPartial: false))),
            event(2, .sessionStarted(SessionStarted(
                backendSessionID: "native", model: "claude", cwd: ownerWorktree, toolNames: []))),
        ]
        #expect(AppStore.transcriptWorktreeRoot(in: events) == ownerWorktree)
        #expect(AppStore.transcriptWorktreeRoot(in: [events[0]]) == nil)
    }
}
