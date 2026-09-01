import Foundation
import Testing
import NucleicProtocol

@testable import NucleicCore

/// The composer's Here/Hydrangea destination control is shown iff `meshDispatchOfferable`, and the
/// send path routes a mesh pick on the same predicate. These pin the split between "a mesh exists"
/// (offer the choice) and "a dispatch would land right now" (`meshDispatchPossible`, advisory only)
/// — collapsing the two is what made the control disappear from the composer.
@MainActor
@Suite("Hydrangea destination offer", .serialized, .isolatedContainerSettings)
struct AppStoreMeshDispatchOfferTests {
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

    private func pairedMac(_ id: String, _ label: String, at tick: Date) -> PairedDevice {
        PairedDevice(
            deviceID: id, label: label, staticPublicKey: Data(),
            pairedAt: tick, lastSeenAt: tick, kind: .mac)
    }

    private func pairedPhone(_ id: String, _ label: String, at tick: Date) -> PairedDevice {
        PairedDevice(
            deviceID: id, label: label, staticPublicKey: Data(),
            pairedAt: tick, lastSeenAt: tick, kind: .iphone)
    }

    @Test func offerFollowsThePairedRosterWhileLandingFollowsLivePresence() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let project = try #require(
            await store.addProject(name: "Offer sentinel", rootPath: repo.root, defaultBranch: "main"))

        // A single Mac with no mesh: nothing to dispatch to, so the composer stays uncluttered.
        #expect(!store.hasMeshDispatchHosts)
        #expect(!store.meshDispatchOfferable(for: project))
        #expect(!store.meshDispatchPossible(for: project))

        // An iPhone is not a host — pairing one must not make the destination appear.
        store.pairedDevices = [pairedPhone("phone-sentinel", "Phone sentinel", at: tick)]
        #expect(!store.hasMeshDispatchHosts)
        #expect(!store.meshDispatchOfferable(for: project))

        // A paired Mac that is offline, or simply has not published a presence card carrying this
        // repository yet, is exactly the regression case: the choice is offered (the dispatch parks
        // durably until it comes online) even though nothing would land this instant.
        store.pairedDevices.append(pairedMac("peer-sentinel", "Peer sentinel", at: tick))
        #expect(store.hasMeshDispatchHosts)
        #expect(store.meshDispatchOfferable(for: project))
        #expect(!store.meshDispatchPossible(for: project))
    }

    @Test func aLiveAcknowledgingPeerHoldingTheRepoAlsoLandsNow() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let project = try #require(
            await store.addProject(name: "Landing sentinel", rootPath: repo.root, defaultBranch: "main"))

        store.syncHostID = "self-sentinel"
        store.pairedDevices = [pairedMac("peer-sentinel", "Peer sentinel", at: tick)]
        store.runnerPresenceByHost["peer-sentinel"] = RunnerPresence(
            hostName: "Peer sentinel",
            kind: .mac,
            canRunAgents: true,
            acceptsMeshDispatch: true,
            activeSessionCount: 0,
            maxConcurrent: 4,
            backends: [],
            projects: [ProjectDescriptor(
                projectID: project.id, name: project.name, rootCommitSHA: nil,
                normalizedRemote: nil, defaultBranch: project.defaultBranch.value)],
            canCreateProjects: true,
            updatedAt: tick)
        store.setMeshPeersForTesting([PeerClient.PeerPresence(
            deviceID: "peer-sentinel",
            label: "Peer sentinel",
            connected: true,
            transport: .lan,
            canReceiveSessionTransfer: true,
            canAcknowledgeDispatch: true)])

        #expect(store.meshDispatchPossible(for: project))
        #expect(store.meshDispatchOfferable(for: project))
    }
}
