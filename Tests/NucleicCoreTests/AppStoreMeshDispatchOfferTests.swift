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

    /// A live peer that advertises unified-projection readiness (§10.7). `meshDispatchCandidates`
    /// is gated on it since Phase 3 — a Mac whose rows we're hard-blocking would swallow the
    /// dispatched chat — so a fixture that predates the gate scores an empty mesh and stops
    /// exercising the ranking these tests are about.
    private func livePeer(_ id: String, _ label: String) -> PeerClient.PeerPresence {
        MeshReadinessFixture.readyPeer(
            id, label: label,
            canReceiveSessionTransfer: true, canAcknowledgeDispatch: true)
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
        await store.applyMeshPeersForTesting([livePeer("peer-sentinel", "Peer sentinel")])

        #expect(store.meshDispatchPossible(for: project))
        #expect(store.meshDispatchOfferable(for: project))
    }

    /// The summary-addressed overloads the composer actually calls. A local selection resolves to
    /// its `Project` and answers identically to the tests above; a peer Mac's project can't be
    /// scored against this Mac's presence cards at all — the repository is the owner's — so the
    /// only local fact worth asking is whether the owner can be handed the chat right now.
    @Test func aPeerProjectFollowsTheOwnersReachability() async throws {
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
        // The peer's project is offered on the roster, as before — a mesh you built is worth
        // showing while it sleeps. But it is NOT selectable while the owner is unreachable: it is
        // the machine that would do the ranking, and nothing can be handed to it.
        #expect(store.meshDispatchOfferable(for: remote))
        #expect(!store.meshDispatchPossible(for: remote))

        // Owner connected and acknowledging: now the pick can be delivered, and the owner takes it
        // from there (parking it on itself if its own mesh turns out to be empty).
        await store.applyMeshPeersForTesting([livePeer("peer-sentinel", "Peer sentinel")])
        #expect(store.meshDispatchPossible(for: remote))
        #expect(store.meshDispatchOutlook(for: remote) == .unattributed)
    }

    /// A host that is free but simply hasn't cloned the repository yet. `MeshDispatchScorer.rank`
    /// accepts it as a **cloner** whenever a clone URL exists and it advertises `canCreateProjects`
    /// — `HydrangeaNodeDispatch.attemptDispatch` sends `createProject` and then starts the chat —
    /// so the composer must offer it. Until 2026-09-03 the gate asked only whether some card
    /// *held* the repo, which greyed the row out on a mesh that would have taken the chat happily
    /// and blamed it on nobody being free.
    @Test func aFreeHostThatDoesNotHoldTheRepoLandsAsACloner() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let project = try #require(
            await store.addProject(name: "Cloner sentinel", rootPath: repo.root, defaultBranch: "main"))

        store.syncHostID = "self-sentinel"
        store.pairedDevices = [pairedMac("peer-sentinel", "Peer sentinel", at: tick)]
        // The identity the presence publisher caches: this repo has an origin, so a dispatch has
        // something to hand a cloner. (`rank` consults the clone URL only for nil-ness.)
        store.projectDescriptorCache[project.id] = ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: "root-sentinel",
            normalizedRemote: "example.com/sentinel/repo",
            defaultBranch: project.defaultBranch.value)
        // Free, willing, and holding nothing — a bare runner.
        func bareHost(canCreateProjects: Bool) -> RunnerPresence {
            RunnerPresence(
                hostName: "Peer sentinel", kind: .mac, canRunAgents: true,
                acceptsMeshDispatch: true, activeSessionCount: 0, maxConcurrent: 4,
                backends: [], projects: [], canCreateProjects: canCreateProjects, updatedAt: tick)
        }
        store.runnerPresenceByHost["peer-sentinel"] = bareHost(canCreateProjects: true)
        await store.applyMeshPeersForTesting([livePeer("peer-sentinel", "Peer sentinel")])

        #expect(store.meshDispatchAvailable(for: project))
        #expect(store.meshDispatchPossible(for: project))
        // Named, so the composer can say the first send waits on a clone.
        #expect(store.meshDispatchOutlook(for: project) == .cloner(hostName: "Peer sentinel"))

        // A host that can't create projects is not a cloner — nothing would land on it.
        store.runnerPresenceByHost["peer-sentinel"] = bareHost(canCreateProjects: false)
        #expect(store.meshDispatchOutlook(for: project) == .unavailable)
        store.runnerPresenceByHost["peer-sentinel"] = bareHost(canCreateProjects: true)

        // Neither is a project with nothing to clone *from*: a repo with no origin remote can only
        // ever run where it already exists, which is the phone's holders-only case.
        store.projectDescriptorCache[project.id] = ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: "root-sentinel",
            normalizedRemote: nil, defaultBranch: project.defaultBranch.value)
        #expect(store.meshDispatchOutlook(for: project) == .unavailable)
    }

    /// Holders outrank cloners (`MeshDispatchScorer.rank` sorts `mustClone` last), so when one host
    /// already has the repo the composer names it and promises no clone — the widened gate adds
    /// hosts to the bottom of the ranking, it does not reshuffle the top.
    @Test func aHolderIsNamedAheadOfACloner() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let project = try #require(
            await store.addProject(name: "Ranking sentinel", rootPath: repo.root, defaultBranch: "main"))

        store.syncHostID = "self-sentinel"
        let descriptor = ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: "root-sentinel",
            normalizedRemote: "example.com/sentinel/repo",
            defaultBranch: project.defaultBranch.value)
        store.projectDescriptorCache[project.id] = descriptor
        store.pairedDevices = [
            pairedMac("host-a-bare", "Bare host", at: tick),
            pairedMac("host-b-holder", "Holding host", at: tick),
        ]
        func card(_ name: String, projects: [ProjectDescriptor]) -> RunnerPresence {
            RunnerPresence(
                hostName: name, kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
                activeSessionCount: 0, maxConcurrent: 4, backends: [],
                projects: projects, canCreateProjects: true, updatedAt: tick)
        }
        // "host-a-bare" sorts first by hostID, so a gate that ignored `mustClone` would name it.
        store.runnerPresenceByHost["host-a-bare"] = card("Bare host", projects: [])
        store.runnerPresenceByHost["host-b-holder"] = card("Holding host", projects: [descriptor])
        await store.applyMeshPeersForTesting([
            livePeer("host-a-bare", "Bare host"),
            livePeer("host-b-holder", "Holding host"),
        ])

        #expect(store.meshDispatchOutlook(for: project) == .holder(hostName: "Holding host"))
    }
}

/// Apply the fake roster through both steps of the live peer feed. Kept in this fixture file so
/// `Support.swift` contains only the shared READY-presence builder requested by the Phase-3 audit.
@MainActor
private extension AppStore {
    func applyMeshPeersForTesting(
        _ peers: [PeerClient.PeerPresence], timeoutMs: Int = 8000
    ) async {
        setMeshPeersForTesting(peers)
        await projectionFoldPeers(peers)
        let expected = Set(
            peers.filter { $0.connected && $0.deviceID != projectionLocalHostID }.map(\.deviceID))
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            await projectionPublish()
            let actual = Set(projection.hosts
                .filter { $0.id != projectionLocalHostID }.map(\.id))
            if actual == expected { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}
