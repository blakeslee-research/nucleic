import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh

@testable import NucleicCore

/// Starting a chat in a project that lives on a *peer* Mac, from this Mac's composer. The
/// interface parity rule is that such a send behaves like a local one — it puts the chat's shell
/// up on the same runloop turn, carries the attachments the user staged, and says what went wrong
/// where the user is looking instead of failing silently. These pin the parts of that which don't
/// need a live mesh: the stand-in, the attachment budget, and every failure arm.
@MainActor
@Suite("Remote chat start", .serialized, .isolatedContainerSettings)
struct RemoteChatStartTests {
    private func makeStore(repo: GitTestRepo, tick: Date) throws -> AppStore {
        AppStore(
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

    private let peerProject = ProjectSummary(
        id: ProjectID(rawValue: "p-remote"), name: "Peer repo",
        hostID: "peer-1", hostLabel: "Studio")

    private func peer(
        canStartChatDirect: Bool, canStartChatOnRequestingDevice: Bool = false
    ) -> PeerClient.PeerPresence {
        PeerClient.PeerPresence(
            deviceID: "peer-1", label: "Studio", connected: true, transport: .lan,
            canStartChatDirect: canStartChatDirect,
            canStartChatOnRequestingDevice: canStartChatOnRequestingDevice)
    }

    /// “Here” is additive to direct start. It stays unavailable against an owner that might ignore
    /// the field and becomes available only when that owner explicitly advertises the coordinator.
    @Test func requesterTargetedStartIsCapabilityGated() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)

        store.setMeshPeersForTesting([peer(canStartChatDirect: true)])
        #expect(!store.canStartRemoteChatHere(in: peerProject))
        #expect(await store.startRemoteChat(
            in: peerProject, message: "start here", runHere: true) == nil)
        #expect(store.lastError?.contains("newer Nucleic build") == true)

        store.setMeshPeersForTesting([peer(
            canStartChatDirect: true, canStartChatOnRequestingDevice: true)])
        #expect(store.canStartRemoteChatHere(in: peerProject))
    }

}
