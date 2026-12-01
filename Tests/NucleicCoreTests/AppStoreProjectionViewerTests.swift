import Foundation
import HydrangeaProjectionStore
import NucleicProjection
import HydrangeaProtocol
import Testing
import HydrangeaMesh
import HydrangeaNode

@testable import NucleicCore

/// The **viewer** half of the unified projection (SDK §10): what this Mac *renders*, for every
/// host in the mesh including itself.
///
/// The property under test throughout is that local is a loopback transport choice rather than a
/// nullable ownership state (§10.12) — this Mac is connected to the same schema-blind row store
/// under its real host id, its broadcasts travel the same DTO pipeline a peer's list pull does,
/// and one fold turns the store into the rows, worker trees and readiness verdicts every accessor
/// answers from. So a local row and a peer row are the same shape by construction, and there is
/// one fold to be right about instead of two that drift.
///
/// Separate from `AppStoreProjectionPublicationTests`, which covers the owner half — what this Mac
/// publishes and what it does when a device acts on it.
@MainActor
@Suite("AppStore projection viewer", .serialized, .isolatedContainerSettings)
struct AppStoreProjectionViewerTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - Fixtures

    private func makeViewerStore(repo: GitTestRepo) -> AppStore {
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: now)
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let store = AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir, now: now
        ) { session in
            ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m",
                    cwd: session.worktreePath ?? "/tmp", toolNames: ["Write"])))
                e.emit(.assistantText(TextChunk(
                    messageID: "m1", text: "on it", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        store.syncHostName = "Viewer Mac"
        return store
    }

    /// Poll a main-actor condition rather than sleeping a fixed time. Peer folds and open-content
    /// events remain asynchronous even though awaited local mutations have read-after-write parity.
    private func settle(
        timeoutMs: Int = 8000, until condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline, !condition() {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// One peer's product facet at the versions this build understands — the second half of the
    /// two-part readiness gate (§10.7).
    private func projectionFacets(
        _ facet: NucleicPeerFacet = NucleicPeerFacet()
    ) -> [String: JSONValue] {
        NucleicFacetCodec.setting(facet, namespace: NucleicFacetNamespace.projection)
    }

    private func wireSession(
        _ id: String,
        project: String = "peer-project",
        projectName: String = "Peer Project",
        title: String = "peer chat",
        workerParent: SessionID? = nil,
        workerRoot: SessionID? = nil
    ) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: id), projectID: project, projectName: projectName,
            backend: .claudeCode, status: .running, disposition: nil, title: title,
            branch: "nucleic/peer", lastSeq: 7,
            diffStat: DiffStat(filesChanged: 1, added: 2, removed: 1),
            pendingApprovalCount: 1, favorite: false, archived: false,
            model: "claude-x", effort: "high", auto: true,
            updatedAt: t0, lastUserMessageAt: t0,
            workerParentSessionID: workerParent, workerRootSessionID: workerRoot,
            createdAt: t0)
    }

    /// A peer presence card. `ready` mints both halves of the gate together, exactly as a current
    /// build's welcome does; the two are split apart deliberately in the hard-block test.
    private func peer(
        _ deviceID: String,
        label: String,
        ready: Bool = true,
        capability: Bool? = nil,
        facets: [String: JSONValue]? = nil,
        omitFacets: Bool = false,
        connected: Bool = true,
        sessions: [WireSessionSummary] = [],
        remotePeers: [PeerSummary] = [],
        canReceiveSessionTransfer: Bool = false,
        canTransferOnRequest: Bool = false,
        canRouteAppMessages: Bool = false
    ) -> PeerClient.PeerPresence {
        let advertised: [String: JSONValue]?
        if omitFacets {
            advertised = nil
        } else if let facets {
            advertised = facets
        } else {
            advertised = ready ? projectionFacets() : nil
        }
        return PeerClient.PeerPresence(
            deviceID: deviceID, label: label, kind: .mac, connected: connected,
            transport: connected ? .lan : nil,
            remotePeers: remotePeers, sessions: sessions,
            appFacets: advertised,
            canReceiveSessionTransfer: canReceiveSessionTransfer,
            canTransferOnRequest: canTransferOnRequest,
            canRouteAppMessages: canRouteAppMessages,
            canServeUnifiedProjection: capability ?? ready)
    }

    /// Feed a roster through the same two steps `foldHydrangeaPeerSnapshot` does — the mirrored
    /// list for its remaining readers, then the projection store — and wait for the fold.
    private func fold(
        _ store: AppStore, _ peers: [PeerClient.PeerPresence], until condition: () -> Bool
    ) async {
        store.setMeshPeersForTesting(peers)
        await store.projectionFoldPeers(peers)
        await settle(until: condition)
    }

    // MARK: - Recorders

    /// Every typed verb the router handed to the wire, in order.
    private actor CommandLog {
        private var messages: [ClientMsg] = []
        private var hosts: [String] = []

        func record(_ message: ClientMsg, to hostID: String) {
            messages.append(message)
            hosts.append(hostID)
        }

        func sent() -> [ClientMsg] { messages }
        func destinations() -> [String] { hosts }
    }

    private actor RequestLog {
        private var requests: [(request: NucleicAppRequest, hostID: String)] = []

        func record(_ request: NucleicAppRequest, to hostID: String) {
            requests.append((request, hostID))
        }

        func count() -> Int { requests.count }
        func destinations() -> [String] { requests.map(\.hostID) }
        func commands() -> [NucleicAppCommand] { requests.map(\.request.command) }
    }

    // MARK: - Loopback (§10.12)

    /// This Mac's own sessions reach the projection through the loopback: created by the ordinary
    /// path, folded under this Mac's real host id, with `isWorker` derived from the lineage the
    /// wire summary carries rather than from a local-only field the DTO never had.
    @Test func loopbackProjectsLocalSessionsUnderThisMacsHostID() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)
        store.startUnifiedProjection()

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let supervisor = try await store.createSession(
            in: project, title: "supervisor", prompt: "go")
        let worker = try await store.createSession(
            in: project, title: "worker", prompt: "go", spawnedBy: supervisor)

        let local = store.projectionLocalHostID
        #expect(!local.isEmpty, "the loopback connects under a real id, never a nil origin")

        await settle {
            store.projection.sessionRows.contains { $0.sessionID == worker }
                && store.projection.sessionRows.contains { $0.sessionID == supervisor }
        }

        let supervisorRow = try #require(
            store.projection.sessionRows.first { $0.sessionID == supervisor })
        #expect(supervisorRow.hostID == local, "a local row is origin-qualified like any other")
        #expect(supervisorRow.id == NucleicProjectionSessionKey(hostID: local, sessionID: supervisor))
        #expect(supervisorRow.isWorker == false)
        #expect(supervisorRow.projectID == project.id)

        let workerRow = try #require(store.projection.sessionRows.first { $0.sessionID == worker })
        #expect(workerRow.hostID == local)
        #expect(workerRow.isWorker, "isWorker is lineage, not a flag")
        #expect(workerRow.workerParentSessionID == supervisor)

        // The host itself is projected, ready, and marked local.
        let host = try #require(store.projection.hosts.first { $0.id == local })
        #expect(host.isReady, "this Mac always satisfies its own readiness gate")
        #expect(host.isRemote == false)
        #expect(store.projectionUpdateRequired.isEmpty)
    }

    /// The accessors the sidebar and the Workers panel read now answer from the fold, and they
    /// keep the split they always had: a worker belongs to its supervisor's panel, never to the
    /// project's chat list.
    @Test func workerRowsLeaveTheProjectListAndEnterTheWorkersPanel() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)
        store.startUnifiedProjection()

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let supervisor = try await store.createSession(
            in: project, title: "supervisor", prompt: "go")
        let worker = try await store.createSession(
            in: project, title: "worker", prompt: "go", spawnedBy: supervisor)

        await settle {
            store.projectionAnswers
                && store.projection.sessionRows.contains { $0.sessionID == worker }
        }

        let listed = store.summaries(for: project.id)
        #expect(listed.contains { $0.id == supervisor }, "the supervisor is an ordinary chat")
        #expect(
            !listed.contains { $0.id == worker },
            "a worker is drawn inside its supervisor, not beside it")

        let workers = store.workerSummaries(for: supervisor)
        #expect(workers.map(\.id) == [worker])
        #expect(store.workerAnchor(for: worker) == supervisor, "a worker anchors on its lineage")

        store.openSessionID = supervisor
        await store.awaitOpenSessionSettled()
        #expect(store.openSessionHasWorkers, "the panel opens off the projected lineage")

        // A projected local row bridges back to the summary shape with its origin markers nilled —
        // every id-addressed local verb keys on `hostID == nil` meaning "ours".
        let bridged = try #require(workers.first)
        #expect(bridged.hostID == nil)
        #expect(bridged.title == "worker")
    }

    /// Every awaited local row mutation returns on the far side of its own loopback revision.
    /// These are intentionally immediate reads: adding a settle loop would hide the contract.
    @Test func awaitedLocalMutationsHaveProjectionReadAfterWrite() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)
        store.startUnifiedProjection()

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(in: project, title: "first", prompt: "")
        #expect(store.summaries(for: project.id).first { $0.id == sessionID }?.title == "first")

        await store.setSessionFavorite(sessionID, true)
        #expect(store.summaries(for: project.id).first { $0.id == sessionID }?.favorite == true)

        let summary = try #require(store.summaries(for: project.id).first { $0.id == sessionID })
        await store.renameSession(summary, to: "renamed")
        #expect(store.summaries(for: project.id).first { $0.id == sessionID }?.title == "renamed")

        await store.setSessionArchived(sessionID, true)
        #expect(!store.summaries(for: project.id).contains { $0.id == sessionID })
        #expect(store.archivedSummaries(for: project.id).contains { $0.id == sessionID })

        await store.setSessionArchived(sessionID, false)
        #expect(store.summaries(for: project.id).contains { $0.id == sessionID })

        await store.deleteSession(sessionID)
        #expect(!store.projectionRows.contains { $0.sessionID == sessionID })
        #expect(!store.summaries(for: project.id).contains { $0.id == sessionID })
    }

    /// Rebinding the loopback stages the new generation before retiring the old one. The published
    /// projection and open content therefore remain a complete old-or-new snapshot throughout.
    @Test func localHostIDRebindNeverPublishesAnEmptyIntermediateState() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)
        store.startUnifiedProjection()

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(in: project, title: "open", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()
        await store.projectionOpenLocalContent(sessionID)
        await settle {
            store.openContent != nil && store.openProjection != nil
                && !store.projectionRows.isEmpty
        }
        #expect(store.openContent != nil)
        #expect(store.openProjection != nil)
        #expect(!store.projectionRows.isEmpty)

        let completion = CompletionFlag()
        store.syncHostID = "rebound-local-host"
        let rebind = Task { @MainActor in
            _ = await store.projectionLocalBinding()
            await completion.finish()
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await completion.isFinished()), ContinuousClock.now < deadline {
            #expect(store.openContent != nil)
            #expect(store.openProjection != nil)
            #expect(!store.projectionRows.isEmpty)
            await Task.yield()
        }
        await rebind.value

        #expect(store.projectionConnectedLocalHostID == "rebound-local-host")
        #expect(store.openContent != nil)
        #expect(store.openProjection != nil)
        #expect(!store.projectionRows.isEmpty)
        #expect(store.projectionRows.contains {
            $0.hostID == "rebound-local-host" && $0.sessionID == sessionID
        })
    }

    /// Launch shape: the loopback is seeded under the fallback id, then the real id resolves while
    /// the Mac sits idle. The rows must follow the id without waiting for some chat to change —
    /// a lazy rebind left an idle Mac's sidebar keyed to an id nothing addressed again.
    @Test func localRowsFollowAnIdentityChangeWithoutALocalBroadcast() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)
        store.startUnifiedProjection()

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(in: project, title: "here", prompt: "go")
        await store.awaitOpenSessionSettled()
        await settle { store.projectionRows.contains { $0.sessionID == sessionID } }
        // Let the run's trailing broadcasts drain: any one of them rebinds lazily, which would
        // mask whether the identity change rebinds on its own.
        await settleUntilProjectionStoreIsQuiet(store)
        let seededUnder = try #require(store.projectionConnectedLocalHostID)
        #expect(seededUnder != "resolved-local-host")

        store.syncHostID = "resolved-local-host"
        await settle {
            store.projectionRows.contains {
                $0.hostID == "resolved-local-host" && $0.sessionID == sessionID
            }
        }

        #expect(store.projectionConnectedLocalHostID == "resolved-local-host")
        #expect(store.projectionRows.contains {
            $0.hostID == "resolved-local-host" && $0.sessionID == sessionID
        })
        #expect(!store.projectionRows.contains { $0.hostID == seededUnder })
        #expect(store.summaries(for: project.id).contains { $0.id == sessionID })
    }

    /// The peer roster fold reads the live id as "self". When it lands between an identity change
    /// and the rebind's commit, the loopback is still connected under the previous id — which the
    /// roster doesn't list. Forgetting that host wiped every local row, emptying the sidebar.
    @Test func peerRosterFoldNeverForgetsTheLoopbackDuringAnIdentityChange() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)
        store.startUnifiedProjection()

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(in: project, title: "here", prompt: "go")
        await store.awaitOpenSessionSettled()
        await settle { store.projectionRows.contains { $0.sessionID == sessionID } }

        await settleUntilProjectionStoreIsQuiet(store)

        let roster = [peer("peer-mac", label: "Studio", sessions: [wireSession("peer-chat")])]
        store.syncHostID = "resolved-local-host"
        store.setMeshPeersForTesting(roster)
        let completion = CompletionFlag()
        let folding = Task { @MainActor in
            await store.projectionFoldPeers(roster)
            await completion.finish()
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await completion.isFinished()), ContinuousClock.now < deadline {
            #expect(store.projectionRows.contains { $0.sessionID == sessionID })
            await Task.yield()
        }
        await folding.value

        await settle {
            store.projectionRows.contains {
                $0.hostID == "resolved-local-host" && $0.sessionID == sessionID
            } && store.projectionRows.contains { $0.sessionID.rawValue == "peer-chat" }
        }
        #expect(store.projectionRows.contains {
            $0.hostID == "resolved-local-host" && $0.sessionID == sessionID
        })
        #expect(store.projectionRows.contains {
            $0.hostID == "peer-mac" && $0.sessionID.rawValue == "peer-chat"
        })
        #expect(store.summaries(for: project.id).contains { $0.id == sessionID })
    }

    /// A relaunch reads this Mac's id from the last launch instead of seeding under the display
    /// name, so when the node confirms the same id there is nothing to re-key.
    @Test func aRelaunchSeedsUnderTheRememberedIDAndNeverRebinds() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let previousLaunch = makeViewerStore(repo: repo)
        previousLaunch.syncHostID = "remembered-host"

        let store = makeViewerStore(repo: repo)
        #expect(store.syncHostID == nil)
        #expect(store.projectionLocalHostID == "remembered-host")
        store.startUnifiedProjection()
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(in: project, title: "here", prompt: "go")
        await store.awaitOpenSessionSettled()
        await settleUntilProjectionStoreIsQuiet(store)
        #expect(store.projectionConnectedLocalHostID == "remembered-host")
        let connection = await store.projectionConnection(for: "remembered-host")
        #expect(connection != nil)

        store.syncHostID = "remembered-host"
        await settleUntilProjectionStoreIsQuiet(store)
        #expect(await store.projectionConnection(for: "remembered-host") == connection)
        #expect(store.projectionRows.contains {
            $0.hostID == "remembered-host" && $0.sessionID == sessionID
        })
    }

    /// A Hydrangea reset mints a new identity, so the remembered id must not outlive it.
    @Test func forgettingTheRememberedIDFallsBackToTheDisplayName() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let previousLaunch = makeViewerStore(repo: repo)
        previousLaunch.syncHostID = "old-identity"
        previousLaunch.forgetRememberedLocalHostID()

        let store = makeViewerStore(repo: repo)
        #expect(store.projectionLocalHostID == "Viewer Mac")
    }

    // MARK: - Launch loading state

    /// Until launch hydration publishes this Mac's chats the sidebar shows a loading state; the
    /// remembered paired Macs are named as reconnecting from that first render, and a Mac's row
    /// leaves the moment it connects.
    @Test func launchLoadingStateAndRememberedMacsReconnecting() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        var cache = SidebarIdentityCache(
            url: URL(fileURLWithPath: repo.container).appendingPathComponent("sidebar-identity.json"))
        cache.setPairedMacs([.init(id: "studio-id", label: "Studio")])

        let store = makeViewerStore(repo: repo)
        #expect(!store.localSessionsLoaded)
        #expect(store.sidebarMeshStatus.isEmpty)

        await store.loadSessions()
        #expect(store.localSessionsLoaded)
        #expect(store.sidebarMeshStatus
            == [SidebarMeshStatusRow(id: "studio-id", label: "Studio", state: .reconnecting)])

        store.setMeshPeersForTesting([peer("studio-id", label: "Studio")])
        #expect(store.sidebarMeshStatus.isEmpty)

        store.setMeshPeersForTesting([peer("studio-id", label: "Studio", connected: false)])
        #expect(store.sidebarMeshStatus.map(\.state) == [.reconnecting])
    }

    // MARK: - Peers

    /// A peer's rows arrive through the node event path and land in the same fold, with the same
    /// shape as this Mac's — the whole point of feeding local through the loopback.
    @Test func peerRowsFoldWithTheSameShapeAsLocalRows() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)
        store.startUnifiedProjection()

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let localSession = try await store.createSession(in: project, title: "here", prompt: "go")
        await settle { store.projection.sessionRows.contains { $0.sessionID == localSession } }

        let root = SessionID(rawValue: "peer-root")
        await fold(store, [
            peer("peer-mac", label: "Studio", sessions: [
                wireSession("peer-root", title: "peer supervisor"),
                wireSession(
                    "peer-worker", title: "peer worker", workerParent: root, workerRoot: root),
            ]),
        ]) {
            store.projection.sessionRows.contains { $0.hostID == "peer-mac" }
        }

        let peerRoot = try #require(
            store.projection.sessionRows.first { $0.sessionID == root })
        #expect(peerRoot.hostID == "peer-mac")
        #expect(peerRoot.hostLabel == "Studio")
        #expect(peerRoot.isWorker == false)
        #expect(peerRoot.title == "peer supervisor")
        #expect(peerRoot.projectID.rawValue == "peer-project")

        let peerWorker = try #require(
            store.projection.sessionRows.first {
                $0.sessionID == SessionID(rawValue: "peer-worker")
            })
        #expect(peerWorker.hostID == "peer-mac")
        #expect(peerWorker.isWorker, "lineage reads the same whichever Mac published it")
        #expect(peerWorker.workerParentSessionID == root)

        // Identical shape: the two origins differ only in the origin fields.
        let localRow = try #require(
            store.projection.sessionRows.first { $0.sessionID == localSession })
        #expect(localRow.hostID == store.projectionLocalHostID)
        #expect(store.projectionWorkerRows(for: root, on: "peer-mac").map(\.sessionID)
            == [SessionID(rawValue: "peer-worker")])

        // And a host that leaves the roster takes its rows with it.
        await fold(store, []) {
            !store.projection.sessionRows.contains { $0.hostID == "peer-mac" }
        }
        #expect(!store.projection.sessionRows.contains { $0.hostID == "peer-mac" })
        #expect(store.projection.sessionRows.contains { $0.sessionID == localSession })
    }

    /// A connection generation is transport authority, not a cache key. Reconnect must retire it
    /// even when the peer's label and capability card are byte-for-byte unchanged.
    @Test func reconnectMintsANewGenerationAndRejectsTheOldOne() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)
        store.startUnifiedProjection()

        let connected = peer(
            "peer-mac", label: "Studio", sessions: [wireSession("current")])
        await fold(store, [connected]) {
            store.projectionRows.contains { $0.sessionID.rawValue == "current" }
        }
        let old = try #require(
            await store.projectionStore.currentConnection(for: "peer-mac"))

        await store.projectionFoldPeers([
            peer("peer-mac", label: "Studio", connected: false),
        ])
        await store.projectionFoldPeers([connected])
        let fresh = try #require(
            await store.projectionStore.currentConnection(for: "peer-mac"))
        #expect(fresh != old)

        await store.projectionStore.upsertSession(
            wireSession("stale"), for: "peer-mac", connection: old)
        await store.projectionPublish()
        #expect(!store.projectionRows.contains { $0.sessionID.rawValue == "stale" })
        #expect(store.projectionRows.contains { $0.sessionID.rawValue == "current" })
    }

    // MARK: - Hard block (§10.7)

    /// A peer that fails either half of the two-part gate contributes **no** rows and exactly one
    /// update-required entry — the reason naming which half it failed, so the prompt can say what
    /// is actually wrong.
    @Test func anUnreadyPeerContributesOneUpdateEntryAndNoRows() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)
        store.startUnifiedProjection()

        // Half one missing: the generic capability the wire card advertises.
        await fold(store, [
            peer(
                "old-mac", label: "Old Mac", capability: false, facets: projectionFacets(),
                sessions: [wireSession("old-1")]),
        ]) {
            !store.projectionUpdateRequired.isEmpty
        }

        #expect(store.projectionUpdateRequired.count == 1)
        let entry = try #require(store.projectionUpdateRequired.first)
        #expect(entry.hostID == "old-mac")
        #expect(entry.hostLabel == "Old Mac")
        #expect(entry.reason == .missingGenericCapability)
        #expect(entry.connectivity == .connected(transport: .lan))
        #expect(
            !store.projection.sessionRows.contains { $0.hostID == "old-mac" },
            "a hard-blocked host publishes nothing we would render half-right")
        #expect(store.projectionHostIsReady("old-mac") == false)

        // Half two missing: the capability is advertised, but the product facet isn't there, so
        // the peer cannot actually be speaking this projection's schema.
        await fold(store, [
            peer(
                "half-mac", label: "Half Mac", capability: true, omitFacets: true,
                sessions: [wireSession("half-1")]),
        ]) {
            store.projectionUpdateRequired.contains { $0.hostID == "half-mac" }
        }

        let second = try #require(store.projectionUpdateRequired.first { $0.hostID == "half-mac" })
        #expect(second.reason == .missingProductFacet)
        #expect(!store.projection.sessionRows.contains { $0.hostID == "half-mac" })

        // A facet from a *newer* build than this viewer understands is the same hard block, named
        // differently — the viewer, not the owner, is the one that needs updating.
        await fold(store, [
            peer(
                "new-mac", label: "New Mac", capability: true,
                facets: projectionFacets(NucleicPeerFacet(version: 99)),
                sessions: [wireSession("new-1")]),
        ]) {
            store.projectionUpdateRequired.contains { $0.hostID == "new-mac" }
        }
        let third = try #require(store.projectionUpdateRequired.first { $0.hostID == "new-mac" })
        #expect(third.reason == .unsupportedProductFacetVersion)
        #expect(!store.projection.sessionRows.contains { $0.hostID == "new-mac" })
    }

    // MARK: - Owner router (§10.11)

    /// The router is the one place a verb decides *where* it runs: this Mac's chats run in
    /// process, a peer's ride the wire, and a peer too old for the verb is refused with a reason
    /// rather than silently doing nothing.
    @Test func routerRunsLocalInProcessAndSendsRemoteToItsOwner() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)
        store.startUnifiedProjection()

        let commands = CommandLog()
        let requests = RequestLog()
        store.projectionPeerCommandSender = { message, hostID in
            await commands.record(message, to: hostID)
            return .sent
        }
        store.projectionAppRequestSender = { request, hostID in
            await requests.record(request, to: hostID)
            for kind in [
                NucleicAppEventKind.accepted,
                .completed(message: "remote done", artifact: nil),
            ] {
                let event = NucleicAppEvent(requestID: request.requestID, event: kind)
                await store.projectionReceiveAppEvent(
                    HydrangeaAppMessage(
                        namespace: NucleicFacetNamespace.command,
                        body: try! event.jsonValue()),
                    from: hostID)
            }
            return .sent
        }

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(in: project, title: "notes", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()
        await settle { store.projection.sessionRows.contains { $0.sessionID == sessionID } }

        await fold(store, [
            peer("peer-mac", label: "Studio", canRouteAppMessages: true),
            peer("plain-mac", label: "Plain Mac"),
        ]) {
            store.projectionHostIsReady("peer-mac") && store.projectionHostIsReady("plain-mac")
        }

        let router = store.ownerRouter
        let local = store.projectionLocalHostID
        #expect(router.isLocal(local))
        #expect(router.isLocal(nil), "a summary with no host is one of ours by construction")
        #expect(router.isLocal("peer-mac") == false)

        // 1. A product command addressed at this Mac runs through the very dispatcher the sync
        //    server hands a peer's request to — so the in-process path and the wire path cannot
        //    diverge — and nothing touches the wire.
        let broadcasts = await store.broadcasts()
        let notes = NoteWatcher()
        await notes.start(broadcasts, session: sessionID, text: "routed locally")

        let localOutcome = await router.route(
            .note(
                session: NucleicProjectionSessionKey(hostID: local, sessionID: sessionID),
                text: "routed locally", icon: nil),
            requestID: "viewer-note-1")
        #expect(localOutcome == .app(
            hostID: local, terminal: .completed(message: nil, artifact: nil)))
        #expect(localOutcome.delivered)
        #expect(await requests.count() == 0, "a local command never rides the wire")

        var landed = await notes.seen()
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, !landed {
            try? await Task.sleep(for: .milliseconds(20))
            landed = await notes.seen()
        }
        #expect(landed, "the local route really ran the command, it didn't just report .local")

        // 2. The same command addressed at a peer rides `appRequest` in the command namespace.
        let remoteOutcome = await router.route(
            .note(
                session: NucleicProjectionSessionKey(
                    hostID: "peer-mac", sessionID: SessionID(rawValue: "peer-1")),
                text: "over there", icon: nil),
            requestID: "viewer-note-2")
        #expect(remoteOutcome == .app(
            hostID: "peer-mac",
            terminal: .completed(message: "remote done", artifact: nil)))
        #expect(await requests.destinations() == ["peer-mac"])
        #expect(await requests.commands().count == 1)

        // 3. A peer that doesn't route app messages is refused with a reason, not a silent no-op.
        let unsupported = await router.route(
            .note(
                session: NucleicProjectionSessionKey(
                    hostID: "plain-mac", sessionID: SessionID(rawValue: "plain-1")),
                text: "nope", icon: nil),
            requestID: "viewer-note-3")
        #expect(unsupported == .unsupported(hostID: "plain-mac"))
        #expect(unsupported.delivered == false)
        #expect(store.lastError?.contains("Plain Mac") == true)
        #expect(await requests.destinations() == ["peer-mac"], "nothing more went out")

        // 4. A typed generic verb on a peer's row sends the verb and converges the mirrored row.
        let favorite = await router.setFavorite(
            SessionID(rawValue: "peer-1"), true, on: "peer-mac", about: "peer chat")
        #expect(favorite == .sent(hostID: "peer-mac"))
        let sent = await commands.sent()
        #expect(sent.count == 2, "the verb, then the convergence pull")
        if case .setFavorite(let id, let value) = sent.first {
            #expect(id == SessionID(rawValue: "peer-1"))
            #expect(value)
        } else {
            Issue.record("the first message should be the verb itself, got \(String(describing: sent.first))")
        }
        if case .listSessions = sent.last {} else {
            Issue.record("a mutating verb converges the mirrored row with a list pull")
        }
        #expect(await commands.destinations() == ["peer-mac", "peer-mac"])

        // 5. The same verb on one of *our* rows never reaches the wire at all.
        let localFavorite = await router.setFavorite(sessionID, true, on: nil)
        #expect(localFavorite == .local)
        #expect(await commands.sent().count == 2, "still just the peer's two")
        await settle { store.summaries.first { $0.id == sessionID }?.favorite == true }
        #expect(store.summaries.first { $0.id == sessionID }?.favorite == true)

        // 6. An unreachable owner changes nothing and says so.
        store.projectionPeerCommandSender = { _, _ in .noSession }
        let unreachable = await router.setFavorite(
            SessionID(rawValue: "peer-1"), false, on: "peer-mac", about: "peer chat")
        #expect(unreachable == .unreachable(hostID: "peer-mac"))
        #expect(store.lastError?.hasPrefix("This Mac isn’t connected to ") == true)
        #expect(store.lastError?.hasSuffix(" right now, so nothing was sent.") == true)

        // A message that cannot be sent as it is says so, and is not called a lost connection.
        store.projectionPeerCommandSender = { _, _ in .refused }
        let refused = await router.setFavorite(
            SessionID(rawValue: "peer-1"), false, on: "peer-mac", about: "peer chat")
        #expect(refused == .unreachable(hostID: "peer-mac"))
        #expect(store.lastError?.contains("couldn’t be sent to ") == true)
        #expect(store.lastError?.contains(" as it is. Nothing was changed.") == true)
        #expect(store.lastError?.contains("isn’t connected") == false)
    }

    /// App requests register before send, retain a failed terminal reason, and a transport loss
    /// tears down the outstanding waiter instead of leaving it parked until the wall-clock timeout.
    @Test func routerCorrelatesFailureAndCancelsOnDisconnect() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)
        store.startUnifiedProjection()
        let connected = peer("peer-mac", label: "Studio", canRouteAppMessages: true)
        await fold(store, [connected]) { store.projectionHostIsReady("peer-mac") }

        store.projectionAppRequestSender = { request, hostID in
            for kind in [
                NucleicAppEventKind.accepted,
                .failed(message: "the owner refused this command"),
            ] {
                await store.projectionReceiveAppEvent(
                    HydrangeaAppMessage(
                        namespace: NucleicFacetNamespace.command,
                        body: try! NucleicAppEvent(
                            requestID: request.requestID, event: kind).jsonValue()),
                    from: hostID)
            }
            return .sent
        }
        let destination = NucleicProjectionSessionKey(
            hostID: "peer-mac", sessionID: SessionID(rawValue: "peer-chat"))
        let failed = await store.ownerRouter.route(
            .note(session: destination, text: "try", icon: nil), requestID: "failed-request")
        #expect(failed == .app(
            hostID: "peer-mac", terminal: .failed(message: "the owner refused this command")))
        #expect(store.lastError == "the owner refused this command")

        store.projectionAppRequestSender = { _, _ in .sent }
        let pending = Task { @MainActor in
            await store.ownerRouter.route(
                .note(session: destination, text: "wait", icon: nil),
                requestID: "disconnect-request")
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while await store.projectionAppRequestCorrelator.count(hostID: "peer-mac") == 0,
              ContinuousClock.now < deadline {
            await Task.yield()
        }
        #expect(await store.projectionAppRequestCorrelator.count(hostID: "peer-mac") == 1)

        let disconnected = peer(
            "peer-mac", label: "Studio", connected: false, canRouteAppMessages: true)
        store.setMeshPeersForTesting([disconnected])
        await store.projectionFoldPeers([disconnected])
        #expect(await pending.value == .unreachable(hostID: "peer-mac"))
        #expect(store.lastError?.contains("disconnected") == true)
        #expect(await store.projectionAppRequestCorrelator.count(hostID: "peer-mac") == 0)
    }

    /// Contextual buttons gate on the owner's capability, not on origin: this Mac always supports
    /// its own verbs, a peer only what it advertised, and an unknown host nothing.
    @Test func ownerSupportsGatesOnTheOwnersCapabilityNotOrigin() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)
        store.setMeshPeersForTesting([
            peer("capable-mac", label: "Studio", canTransferOnRequest: true),
            peer("plain-mac", label: "Plain Mac"),
        ])
        let router = store.ownerRouter

        #expect(router.ownerSupports(nil, { $0.canTransferOnRequest }))
        #expect(router.ownerSupports(store.projectionLocalHostID, { $0.canTransferOnRequest }))
        #expect(router.ownerSupports("capable-mac", { $0.canTransferOnRequest }))
        #expect(!router.ownerSupports("plain-mac", { $0.canTransferOnRequest }))
        #expect(!router.ownerSupports("unknown-mac", { $0.canTransferOnRequest }))
    }

    /// Nucleic-side commands (Mark Done, the PR draft, Context Switch controls, the misroute carry
    /// choice) gate on the owner's `com.nucleic.commands` facet, never a welcome bit: a peer needs
    /// both app-message routing and the facet version this build sends. A command aimed at an
    /// owner that lacks it is refused without touching the wire.
    @Test func ownerAcceptsGatesOnTheCommandsFacet() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)
        let commands = NucleicCommandsFacet.current.setting(in: projectionFacets())
        var futureFacet = NucleicCommandsFacet.current
        futureFacet.markSessionDone = 2
        store.setMeshPeersForTesting([
            peer("capable-mac", label: "Studio", facets: commands, canRouteAppMessages: true),
            peer("older-mac", label: "Older", canRouteAppMessages: true),
            peer("unrouted-mac", label: "Unrouted", facets: commands),
            peer(
                "future-mac", label: "Future",
                facets: futureFacet.setting(in: projectionFacets()), canRouteAppMessages: true),
        ])
        let router = store.ownerRouter

        #expect(router.ownerAccepts(nil, \.markSessionDone))
        #expect(router.ownerAccepts(store.projectionLocalHostID, \.markSessionDone))
        #expect(router.ownerAccepts("capable-mac", \.markSessionDone))
        #expect(router.ownerAccepts("capable-mac", \.contextSwitchControls))
        #expect(!router.ownerAccepts("older-mac", \.markSessionDone))
        #expect(!router.ownerAccepts("unrouted-mac", \.markSessionDone))
        #expect(!router.ownerAccepts("future-mac", \.markSessionDone))
        #expect(router.ownerAccepts("future-mac", \.pullRequestDraft))
        #expect(!router.ownerAccepts("unknown-mac", \.markSessionDone))

        let refused = await router.markSessionDone(
            SessionID(rawValue: "peer-chat"), on: "older-mac", about: "notes")
        #expect(refused == .unsupported(hostID: "older-mac"))
        #expect(store.lastError != nil)
        #expect(await store.projectionAppRequestCorrelator.count(hostID: "older-mac") == 0)
    }

    /// Invalidation is a host-scoped convergence hint: refresh only that peer's list/dashboard.
    @Test func projectionInvalidationSchedulesATargetedRefresh() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)
        let commands = CommandLog()
        store.projectionPeerCommandSender = { message, hostID in
            await commands.record(message, to: hostID)
            return .sent
        }

        let body = try NucleicAppEvent(event: .projectionInvalidated).jsonValue()
        await store.projectionReceiveAppEvent(
            HydrangeaAppMessage(namespace: NucleicFacetNamespace.command, body: body),
            from: "peer-mac")
        let deadline = ContinuousClock.now + .seconds(2)
        while await commands.sent().count < 2, ContinuousClock.now < deadline {
            await Task.yield()
        }

        let sent = await commands.sent()
        #expect(sent.count == 2)
        if sent.count == 2 {
            if case .listSessions = sent[0] {} else {
                Issue.record("invalidation should pull that host's session list first")
            }
            if case .listDashboard = sent[1] {} else {
                Issue.record("invalidation should pull that host's dashboard second")
            }
        }
        #expect(await commands.destinations() == ["peer-mac", "peer-mac"])
    }

    // MARK: - Readiness gating

    /// A Mac whose rows we are already hard-blocking is not somewhere to move a chat *to* — it
    /// would vanish from the sidebar the moment it arrived.
    @Test func transferDestinationsExcludeANotReadyPeer() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)
        store.startUnifiedProjection()

        await fold(store, [
            peer("ready-mac", label: "Ready Mac", canReceiveSessionTransfer: true),
            peer("stale-mac", label: "Stale Mac", ready: false, canReceiveSessionTransfer: true),
        ]) {
            store.projection.hosts.contains { $0.id == "stale-mac" }
        }

        #expect(store.projectionHostIsReady("ready-mac"))
        #expect(store.projectionHostIsReady("stale-mac") == false)

        let destinations = store.transferDestinations()
        #expect(destinations.map(\.deviceID) == ["ready-mac"])
        #expect(
            store.projectionUpdateRequired.map(\.hostID) == ["stale-mac"],
            "the peer we refuse as a destination is the one we're prompting to update")

        // Unknown is not ready. A second-hand destination can only be offered after this viewer
        // has positively observed both halves of its own readiness card.
        #expect(store.projectionHostIsReady("never-seen") == false)
    }

    /// A destination mentioned only in an owner's second-hand topology is omitted until this
    /// viewer has independently folded a ready host card for it.
    @Test func secondHandTransferDestinationRequiresObservedReadiness() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)
        store.startUnifiedProjection()
        let relayed = PeerSummary(
            deviceID: "third-mac", label: "Third Mac", kind: .mac, online: true)
        let owner = peer(
            "owner-mac", label: "Owner Mac", remotePeers: [relayed],
            canTransferOnRequest: true)
        let remote = SessionSummary(wire: wireSession("remote-chat"), hostID: "owner-mac")

        await fold(store, [owner]) { store.projectionHostIsReady("owner-mac") }
        #expect(store.transferDestinations(for: remote).map(\.deviceID) == [store.castOriginID])

        let third = peer("third-mac", label: "Third Mac")
        await fold(store, [owner, third]) { store.projectionHostIsReady("third-mac") }
        // T3 (tenancy plan §7.1.2 table F, critic row 10): a `PeerSummary` carries no trust, so a
        // second-hand destination is offered only when this Mac pins that device as a member.
        // Ready but unpinned here, it stays out.
        #expect(store.transferDestinations(for: remote).map(\.deviceID) == [store.castOriginID])

        store.pairedDevices = [PairedDevice(
            deviceID: "third-mac", label: "Third Mac", staticPublicKey: Data(),
            pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents)]
        #expect(store.transferDestinations(for: remote).map(\.deviceID)
            == [store.castOriginID, "third-mac"])
    }

    // MARK: - Mesh-wide lock fold

    /// The shared ledger publishes queue order, not verdicts, so the cycle detection the local
    /// `LockManager` does for its own queue is repeated over the mesh-wide wait-for edges: a chat
    /// waiting on a peer that is waiting back on it is a real deadlock no single Mac can see.
    @Test func meshLockFoldSeesADeadlockNoSingleMacCanSee() {
        let here = SessionID(rawValue: "here-1")
        let there = SessionID(rawValue: "there-1")
        let third = SessionID(rawValue: "third-1")

        // A one-way wait across hosts is ordinary contention, not a deadlock.
        #expect(AppStore.projectionCycleMembers(in: [here: [there]]).isEmpty)

        // Mutual: each waits on a path the other holds. Both are deadlocked.
        #expect(
            AppStore.projectionCycleMembers(in: [here: [there], there: [here]])
                == [here, there])

        // A longer cycle counts every member, and a waiter hanging off it does not join.
        let ring: [SessionID: Set<SessionID>] = [
            here: [there], there: [third], third: [here],
            SessionID(rawValue: "bystander"): [here],
        ]
        #expect(AppStore.projectionCycleMembers(in: ring) == [here, there, third])

        // A self-wait (the same chat holding and queueing on one path) is not a mesh deadlock the
        // viewer should light up — it can only arise from a stale ledger row.
        #expect(AppStore.projectionCycleMembers(in: [here: [here]]) == [here])
    }

    /// With no Hydrangea node attached there is no shared ledger to read, so the fold answers with
    /// empty sets rather than inventing waiters — the local `LockManager`'s own answer is what the
    /// union then reduces to.
    @Test func meshLockFoldIsEmptyWithoutASharedLedger() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)

        store.projectionMeshLockWaiters = [SessionID(rawValue: "stale")]
        store.projectionMeshDeadlocks = [SessionID(rawValue: "stale")]
        await store.refreshMeshLockFold()

        #expect(store.projectionMeshLockWaiters.isEmpty)
        #expect(store.projectionMeshDeadlocks.isEmpty)
    }

    // MARK: - 0.8.1 (996) stall regressions

    @Test("A publish whose inputs did not change skips the fold entirely")
    func redundantPublishSkipsFold() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)
        store.startUnifiedProjection()
        await fold(store, [peer("peer-mac", label: "Studio", sessions: [wireSession("one")])]) {
            store.projectionRows.contains { $0.sessionID.rawValue == "one" }
        }

        // A peer fold leaves list refreshes in flight that legitimately move the store; the
        // property under test is about a *quiet* store, so wait for one first.
        await settleUntilProjectionStoreIsQuiet(store)
        // One publish primes the fingerprint against the quiet store; the two after it are the
        // redundant ones under test.
        await store.projectionPublish()

        let folds = store.projectionFoldCount
        let before = store.projectionLastFoldInputs
        await store.projectionPublish()
        await store.projectionPublish()
        let after = store.projectionLastFoldInputs
        #expect(
            store.projectionFoldCount == folds,
            """
            redundant publish folded: revision \(String(describing: before?.revision)) → \
            \(String(describing: after?.revision)); hosts \(String(describing: before?.hostRevisions)) → \
            \(String(describing: after?.hostRevisions)); overlaysEqual \(before?.overlays == after?.overlays); \
            talliesEqual \(before?.workerTokenTallies == after?.workerTokenTallies); \
            localHostID \(String(describing: before?.localHostID)) → \(String(describing: after?.localHostID))
            """)

        let connection = try #require(
            await store.projectionStore.currentConnection(for: "peer-mac"))
        await store.projectionStore.upsertSession(
            wireSession("two"), for: "peer-mac", connection: connection)
        await store.projectionPublish()
        #expect(store.projectionFoldCount > folds)
        #expect(store.projectionRows.contains { $0.sessionID.rawValue == "two" })
    }

    /// Polls until the projection store's revision has held still for a stretch and no fold is
    /// scheduled — the quiet state the redundant-publish property is stated for.
    private func settleUntilProjectionStoreIsQuiet(_ store: AppStore) async {
        var last = await store.projectionStore.snapshot().revision
        var stableSince = ContinuousClock.now
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
            let revision = await store.projectionStore.snapshot().revision
            if revision != last {
                last = revision
                stableSince = ContinuousClock.now
                continue
            }
            if ContinuousClock.now - stableSince > .milliseconds(400), !store.projectionFoldScheduled {
                return
            }
        }
    }

    @Test("Reading the local host id never re-reads the identity from the secret store")
    func localHostIDIsMemoised() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)
        for _ in 0..<200 { _ = store.projectionLocalHostID }
        for _ in 0..<200 { _ = store.castOriginID }
        _ = store.projectionRecentRows()
        #expect(store.hydrangeaIdentityLoadCount <= 1)
    }

    @Test("Publishing the projection does not compare it")
    func projectionSetterIsCheap() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeViewerStore(repo: repo)
        store.startUnifiedProjection()
        let sessions = (0..<300).map { wireSession("s\($0)", project: "p\($0 % 10)") }
        await fold(store, [peer("peer-mac", label: "Studio", sessions: sessions)]) {
            store.projectionRows.count >= 300
        }

        let value = store.projection
        let started = ContinuousClock.now
        for _ in 0..<50 { store.projection = value }
        let elapsed = ContinuousClock.now - started
        let underBudget = elapsed < .milliseconds(200)
        #expect(underBudget, "50 projection sets took \(elapsed)")
    }
}

/// Watches the host broadcast stream for one session's note text. An actor because the stream is
/// drained off the main actor while the test polls from it.
private actor NoteWatcher {
    private var found = false

    func start(_ stream: AsyncStream<HostBroadcast>, session: SessionID, text: String) {
        Task {
            for await event in stream {
                guard case .events(let sessionID, let events) = event, sessionID == session else {
                    continue
                }
                for agentEvent in events {
                    guard case .note(let note) = agentEvent.kind, note.text.contains(text) else {
                        continue
                    }
                    self.mark()
                }
            }
        }
    }

    func mark() { found = true }
    func seen() -> Bool { found }
}

private actor CompletionFlag {
    private var done = false

    func finish() { done = true }
    func isFinished() -> Bool { done }
}
