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

    /// The summary-addressed overloads the composer actually calls. A local selection resolves to
    /// its `Project` and answers identically to the tests above; a peer Mac's project can't be
    /// scored against this Mac's presence cards at all — the repository is the owner's — so it
    /// answers the roster-level question instead, which is what keeps the destination control
    /// present and selectable on a remote surface rather than silently missing.
    @Test func aPeerProjectAnswersTheRosterLevelQuestion() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let project = try #require(
            await store.addProject(name: "Summary sentinel", rootPath: repo.root, defaultBranch: "main"))

        let local = ProjectSummary(project)
        let remote = ProjectSummary(
            id: ProjectID(rawValue: "p-remote"), name: "Peer repo",
            defaultBranch: "main", hostID: "peer-sentinel", hostLabel: "Peer sentinel")

        // No mesh: neither origin offers the control, so a remote surface is no more cluttered
        // than a local one.
        #expect(!store.meshDispatchOfferable(for: local))
        #expect(!store.meshDispatchOfferable(for: remote))
        #expect(!store.meshDispatchPossible(for: remote))

        store.pairedDevices = [pairedMac("peer-sentinel", "Peer sentinel", at: tick)]
        // The local summary still defers to the `Project` overload — offered, but not landing.
        #expect(store.meshDispatchOfferable(for: local))
        #expect(!store.meshDispatchPossible(for: local))
        // The peer's project is offered *and* selectable: the owner does the host ranking, and it
        // parks the chat on itself if the mesh turns out to be empty, so there is nothing to grey
        // out honestly from here.
        #expect(store.meshDispatchOfferable(for: remote))
        #expect(store.meshDispatchPossible(for: remote))
    }
}
