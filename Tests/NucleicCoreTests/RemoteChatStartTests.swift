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

    /// The stand-in the composer puts up for a peer Mac's project is the same one it puts up for a
    /// local project — it just has no local `Project` record to name it with.
    @Test func theStandInIsAddressableByProjectIDAlone() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)

        let title = store.beginPendingNewChat(
            in: peerProject.id, message: "  look at the failing test  ", attachmentCount: 2,
            intelligenceLevel: .deep, orchestra: false,
            model: "claude-opus-5-5", effort: "high", auto: true)

        let pending = try #require(store.openPendingNewChat)
        #expect(pending.title == title)
        #expect(pending.projectID == peerProject.id)
        #expect(pending.message == "look at the failing test")
        #expect(pending.attachmentCount == 2)
        #expect(pending.intelligenceLevel == .deep)
        #expect(pending.model == "claude-opus-5-5")
        #expect(pending.effort == "high")
        #expect(pending.auto)
        #expect(pending.failure == nil)
    }

    /// Attachments ride the start frame, and the whole request is one frame — so an oversized set
    /// has to refuse the start outright. Silently dropping them (what the composer used to do) is
    /// the thing this replaces, so the files must still be the user's to resend.
    @Test func oversizedAttachmentsRefuseTheStartInsteadOfBeingDropped() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        store.setMeshPeersForTesting([peer(canStartChatDirect: true)])
        store.beginPendingNewChat(in: peerProject.id, message: "here's the recording")

        let tooBig = PendingAttachment(
            filename: "screen.mov",
            data: Data(count: AppStore.remoteStartAttachmentBudget + 1))
        let id = await store.startRemoteChat(
            in: peerProject, message: "here's the recording", attachments: [tooBig])

        #expect(id == nil)
        // The refusal lands on the stand-in, where the user is looking — not in a toast behind it.
        let failure = try #require(store.openPendingNewChat?.failure)
        #expect(failure.contains("Studio"))
        #expect(failure.contains("attachments"))
    }

    /// A start that can't be delivered is reported. The old path sent a fire-and-forget frame and
    /// said nothing at all, so a chat that never started looked exactly like one that did.
    @Test func anUnreachableOwnerFailsTheStandInRatherThanGoingQuiet() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        store.setMeshPeersForTesting([peer(canStartChatDirect: true)])
        store.beginPendingNewChat(in: peerProject.id, message: "start this")

        // No node lease: the mesh is offline under the composer's feet.
        let id = await store.startRemoteChat(in: peerProject, message: "start this")

        #expect(id == nil)
        let failure = try #require(store.openPendingNewChat?.failure)
        #expect(failure.contains("mesh is offline"))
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

    /// An owner that predates `startChatDirect` still gets the legacy silent verb — but a legacy
    /// start that couldn't even be handed to the transport is still reported.
    @Test func aLegacyOwnerFallsBackToTheSilentVerbAndStillReportsDeliveryFailure() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        store.setMeshPeersForTesting([peer(canStartChatDirect: false)])

        let id = await store.startRemoteChat(in: peerProject, message: "start this")

        #expect(id == nil)
        // No stand-in was up (a background send), so it surfaces as the store's error instead.
        let error = try #require(store.lastError)
        #expect(error.contains("Studio"))
        #expect(store.openPendingNewChat == nil)
    }

    /// A project with no owner isn't a remote start at all — nothing is sent and nothing is claimed.
    @Test func aLocalProjectSummaryIsNotStartedRemotely() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)

        let local = ProjectSummary(id: ProjectID(rawValue: "p-local"), name: "Here")
        #expect(await store.startRemoteChat(in: local, message: "hi") == nil)
        #expect(store.lastError == nil)
    }
}
