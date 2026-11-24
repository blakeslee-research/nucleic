import Foundation
import NucleicProjection
import HydrangeaProtocol
import HydrangeaProjectionStore
import Observation
import Testing
import HydrangeaMesh

@testable import NucleicCore

/// The **owner** half of the unified projection (SDK §10): what this Mac *publishes* about its own
/// sessions and projects, and what it does when a device acts on what it published.
///
/// Deliberately separate from `AppStoreSyncBridgeTests`, which proves the wire path works at all.
/// These are about the *content* of the projection — the facets authored beside the legacy fields,
/// the lineage a worker tree is rebuilt from, the queue state that exists nowhere in the session
/// record, and the command dispatcher's refusals — so they call the bridge surface directly rather
/// than standing a whole `SyncHost` up around it.
@MainActor
@Suite("AppStore projection publication", .serialized, .isolatedContainerSettings)
struct AppStoreProjectionPublicationTests {
    // MARK: - Fixtures

    private func makeStore(repo: GitTestRepo) -> AppStore {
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
        store.syncHostName = "Test Mac"
        return store
    }

    /// A store whose sessions block on one `Write` approval and then finish — the fixture the
    /// owner-side approval resolver needs, since it searches *live controllers*.
    private func makeApprovalStore(repo: GitTestRepo) -> AppStore {
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: now)
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let store = AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir, now: now
        ) { session in
            ScriptedBackend { e, approvals in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be-approval", model: "m",
                    cwd: session.worktreePath ?? "/tmp", toolNames: ["Write"])))
                let request = ApprovalRequest(
                    id: .generate(), sessionID: e.sessionID, toolCallID: "t1", toolName: "Write",
                    input: .object(["path": .string("a.txt")]), title: "Write a.txt", risk: .write,
                    createdAt: now())
                e.emit(.approvalRequested(request))
                let resolved = await approvals.waitForDecision(request)
                e.emit(.approvalResolved(resolved))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        store.syncHostName = "Test Mac"
        return store
    }

    // MARK: - Stream helpers

    /// Buffers everything an `AsyncStream` produces so a test can ask "did this ever arrive?"
    /// without racing the producer — and without iterating one stream twice, which a second
    /// `for await` on the same `AsyncStream` cannot do.
    private actor Collector<Element: Sendable> {
        private var items: [Element] = []

        /// The pump ends on its own when the stream finishes; nothing here outlives the test.
        func start(_ stream: AsyncStream<Element>) {
            Task { for await item in stream { await self.add(item) } }
        }

        func add(_ item: Element) { items.append(item) }

        func first(matching predicate: @Sendable (Element) -> Bool) -> Element? {
            items.first(where: predicate)
        }
    }

    private func waitFor<Element: Sendable>(
        _ collector: Collector<Element>, timeoutMs: Int = 5000,
        matching predicate: @escaping @Sendable (Element) -> Bool
    ) async -> Element? {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            if let hit = await collector.first(matching: predicate) { return hit }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await collector.first(matching: predicate)
    }

    private func waitFor(_ condition: () -> Bool, timeoutMs: Int = 5000) async {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline, !condition() {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Open one control-scope app-event stream and start draining it.
    private func openEvents(
        _ store: AppStore, deviceID: String = "iphone-1"
    ) async -> (peer: SyncAppMessagePeer, events: Collector<SyncAppMessage>) {
        let peer = SyncAppMessagePeer(
            deviceID: deviceID, deviceName: "iPhone", grantedScope: .control)
        let collector = Collector<SyncAppMessage>()
        await collector.start(store.appEvents(for: peer))
        return (peer, collector)
    }

    private func send(
        _ store: AppStore, _ command: NucleicAppCommand, requestID: String,
        from peer: SyncAppMessagePeer
    ) async throws {
        let body = try NucleicAppRequest(requestID: requestID, command: command).jsonValue()
        // An app command arrives on a pinned connection: the sending device is a paired member
        // (the store refuses a sender it has no pin for). Its scope stays the peer's own.
        if !store.pairedDevices.contains(where: { $0.deviceID == peer.deviceID }) {
            store.pairedDevices.append(PairedDevice(
                deviceID: peer.deviceID, label: peer.deviceName, staticPublicKey: Data(),
                pairedAt: Date(timeIntervalSince1970: 1), kind: .iphone))
        }
        try await store.handleAppRequest(
            SyncAppMessage(namespace: NucleicFacetNamespace.command, body: body), from: peer)
    }

    private func event(
        _ collector: Collector<SyncAppMessage>, requestID: String,
        matching predicate: @escaping @Sendable (NucleicAppEventKind) -> Bool
    ) async -> NucleicAppEvent? {
        let message = await waitFor(collector) { message in
            guard let event = try? NucleicAppEvent(jsonValue: message.body),
                  event.requestID == requestID
            else { return false }
            return predicate(event.event)
        }
        return message.flatMap { try? NucleicAppEvent(jsonValue: $0.body) }
    }

    // MARK: - Session publication (§10.2)

    /// The published row and the Mac's own sidebar row are two renderings of one session, so every
    /// field they share must agree — that equivalence is what lets a viewer stop reading the legacy
    /// fields once the facet has replaced them without the two surfaces disagreeing in between.
    @Test func publishedRowAgreesWithLocalSummaryAndCarriesLineage() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(
            in: project, title: "publish me", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        let local = try #require(store.summaries.first { $0.id == sessionID })
        let row = try #require(await store.sessionSummaries().first { $0.sessionID == sessionID })

        // Shared fields, one assertion each so a failure names the field that drifted.
        #expect(row.sessionID == local.id)
        #expect(row.projectID == local.projectID.rawValue)
        #expect(row.title == local.title)
        #expect(row.status == local.status)  // not queued here; queuing has its own test
        #expect(row.disposition == local.disposition)
        #expect(row.diffStat == local.diffStat)
        #expect(row.pendingApprovalCount == local.pendingApprovalCount)
        #expect(row.pendingQuestionCount == local.pendingQuestionCount)
        #expect(row.favorite == local.favorite)
        #expect(row.archived == local.archived)
        #expect(row.auto == local.auto)
        #expect(row.effort == local.effort)
        #expect(row.createdAt == local.createdAt)
        #expect(row.updatedAt == local.updatedAt)
        #expect(row.lastUserMessageAt == local.lastUserMessageAt)
        #expect(row.movedTo == local.movedTo)
        #expect(row.arrivedFrom?.deviceID == local.arrivedFromDeviceID)
        #expect(row.workerParentSessionID == local.spawnedBySessionID)

        // Lineage (§10.2): a user-started chat has no spawn parent and names *itself* as its root,
        // so a partially mirrored tree can still say which tree a stranded child belongs to.
        #expect(row.workerParentSessionID == nil)
        #expect(row.workerRootSessionID == sessionID)
        // The worktree/lock edge is a different ancestry and stays empty for a top-level chat.
        #expect(row.dependencyParentSessionID == nil)

        let session = try #require(store.openSession)
        #expect(row.worktreePath != nil)
        #expect(row.worktreePath == session.worktreePath)
        #expect(row.parentRef == session.parentRef)

        let facet = try #require(row.nucleicFacet)
        #expect(facet.version == 1)
        // Authored as an explicit `false` rather than omitted, so a viewer never has to infer
        // orchestration back out of the effort sentinel.
        #expect(facet.orchestra == false)
        #expect(facet.autoShip == row.autoShip)
        #expect(facet.routedLevel == row.routedLevel)
        #expect(facet.routedPurpose == row.routedPurpose)
        #expect(facet.autoShipFailed == false)
        #expect(facet.autoShipConflict == false)
        #expect(facet.lastEventWasAutoship == false)
        #expect(facet.orchestraBatch == nil)
        #expect(facet.orchestraSequence == nil)
        // No card is offered on a freshly-finished chat.
        #expect(facet.contextSwitchOffer == nil)
        #expect(facet.projectMisroute == nil)
        #expect(facet.autoshipPRSuggestion == nil)
    }

    /// A worker parked on Orchestra's concurrency slot reads `.queued` on the wire however its
    /// stored row settled — and because that state touches no `Session` field, taking the slot must
    /// itself republish the row or every viewer would keep showing the previous turn's outcome.
    @Test func queuedWorkerPublishesQueuedAndRepublishesTheRow() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(in: project, title: "worker", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        let storedStatus = try #require(store.summaries.first { $0.id == sessionID }?.status)
        #expect(storedStatus != .queued)

        let broadcasts = Collector<HostBroadcast>()
        await broadcasts.start(await store.broadcasts())

        store.markOrchestraWorkerQueued(sessionID)

        let update = await waitFor(broadcasts) { event in
            if case .sessionUpdated(let summary) = event {
                return summary.sessionID == sessionID && summary.status == .queued
            }
            return false
        }
        #expect(update != nil, "taking a queue slot must republish the row")

        // …and every later read agrees, while the *stored* row is untouched: the slot is host-side
        // state, not a session field.
        let row = try #require(await store.sessionSummaries().first { $0.sessionID == sessionID })
        #expect(row.status == .queued)
        #expect(store.summaries.first { $0.id == sessionID }?.status == storedStatus)
        #expect(store.openSession?.status == storedStatus)

        // Releasing the slot restores the stored status and republishes again.
        store.clearOrchestraWorkerQueued(sessionID)
        let released = await waitFor(broadcasts) { event in
            if case .sessionUpdated(let summary) = event {
                return summary.sessionID == sessionID && summary.status == storedStatus
            }
            return false
        }
        #expect(released != nil, "releasing a queue slot must republish the row")
    }

    /// Offering a card changes only the facet, so the same republication rule applies to it: the
    /// card rides the session row, and a remote learns about it from nowhere else.
    @Test func offeringAnAutoshipCardRepublishesTheRow() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(in: project, title: "shipper", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        let broadcasts = Collector<HostBroadcast>()
        await broadcasts.start(await store.broadcasts())

        let suggestion = AppStore.AutoshipPRSuggestion(
            sessionID: sessionID, projectID: project.id, branch: "nucleic/shipper",
            remote: "origin", commit: "abc123", proposedBase: "main", createdAt: Date())
        store.publishAutoshipPRSuggestion(suggestion)

        let expectedID = AppStore.autoshipSuggestionID(suggestion.id)
        let update = await waitFor(broadcasts) { event in
            guard case .sessionUpdated(let summary) = event, summary.sessionID == sessionID
            else { return false }
            return summary.nucleicFacet?.autoshipPRSuggestion?.suggestionID == expectedID
        }
        #expect(update != nil, "offering a card must republish the row that carries it")
    }

    // MARK: - Project publication (§10.3)

    @Test func projectRowCarriesRootPathAndFacet() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        // A manifest `BuildRunDetector` recognises, so the facet has a real answer to publish
        // rather than an empty one that would pass whether detection ran or not.
        try repo.write("Package.swift", "// swift-tools-version:6.0\n")
        let store = makeStore(repo: repo)

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))

        let snapshot = await store.dashboardSnapshot()
        let wire = try #require(snapshot.projects.first { $0.id == project.id })

        #expect(wire.rootPath == repo.root)
        // Legacy fields stay populated beside the facet (§10.12's dual emit).
        #expect(wire.isNucleicControlled == project.isNucleicControlled)
        #expect(wire.nvrsionActive == project.nvrsionActive)

        let facet = try #require(wire.nucleicFacet)
        #expect(facet.version == 1)
        #expect(facet.isNucleicControlled == project.isNucleicControlled)
        #expect(facet.nvrsionActive == project.nvrsionActive)
        // A project without nvrsion carries no trunk block at all rather than an empty one.
        #expect(facet.nvrsionTrunk == nil)
        #expect(facet.autoShipBranch == project.autoShipBranch?.value)
        // Absent, not `false`, until the first detection lands: `dashboardSnapshot` reads the cache
        // while building the rows and only *then* kicks the refresh, so the snapshot that first sees
        // a project always predates its manifest read. A viewer can tell "not looked yet" from "no
        // build command" — which is the whole reason the facet is optional.
        #expect(facet.buildRun == nil)

        // The detection lands off the push path and re-pushes; the next snapshot carries it.
        await waitFor { store.dashboardBuildRunFacet(for: project.id) != nil }
        let settled = await store.dashboardSnapshot()
        let reread = try #require(settled.projects.first { $0.id == project.id })
        let settledFacet = try #require(reread.nucleicFacet)
        let buildRun = try #require(settledFacet.buildRun)
        // `Package.swift` offers both, so a phone may show both controls — and a `buildRun` command
        // for either will be honoured rather than refused after a spawn.
        #expect(buildRun.buildAvailable == true)
        #expect(buildRun.runAvailable == true)
    }

    // MARK: - Readiness (§10.7)

    /// Readiness is two-part on purpose: the generic capability *and* the product facet. A host
    /// that advertised one without the other would be taken for projection-capable by half a viewer
    /// and not the other half, so both are minted here and checked together.
    @Test func hostAdvertisesBothHalvesOfProjectionReadiness() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)

        let info = store.hostInfo
        let capabilities = store.capabilities

        let facet = try #require(info.nucleicFacet)
        #expect(facet.version == 1)
        #expect(facet.sessionFacet == 1)
        #expect(facet.projectFacet == 1)
        // `com.nucleic.peer` is reserved but has no schema yet — publishing an empty one would
        // announce a version no viewer could interpret.
        #expect(info.appFacets?[NucleicFacetNamespace.peer] == nil)

        #expect(capabilities.canServeUnifiedProjection)
        #expect(capabilities.canRouteAppMessages)
        #expect(capabilities.canServeTreeApprovals)
        #expect(capabilities.canSkipToolCall)
        #expect(capabilities.canRevertSession)
        #expect(capabilities.canStopBackgroundWatches)
        #expect(capabilities.canReleaseLocks)

        #expect(
            NucleicProjectionReadiness.evaluate(
                capabilities: capabilities, peerFacets: info.appFacets) == .ready)
    }

    // MARK: - Owner-side approval resolution (§10.5)

    /// `openHostID` says what this operator is *looking at*; it has nothing to do with who owns an
    /// approval a phone just answered. Routing the owner-side resolver on it would bounce an owned
    /// approval onto the mesh, so it must ignore viewer state entirely.
    @Test func resolveOwnedApprovalIgnoresWhatThisMacIsViewing() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeApprovalStore(repo: repo)

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(
            in: project, title: "approve me", prompt: "go")
        store.openSessionID = sessionID
        await waitFor { !store.openApprovals.isEmpty }
        let approvalID = try #require(store.openApprovals.first?.id)

        // Now point this Mac at a *peer's* chat, exactly as clicking a mirrored row does. With no
        // node client to dial, the remote subscription finishes immediately — all this test wants
        // is the viewer state it leaves behind.
        let peerSessionID = SessionID.generate()
        store.openRemoteSession(
            WireSessionSummary(
                sessionID: peerSessionID, projectID: project.id.rawValue, projectName: "demo",
                backend: .claudeCode, status: .running, title: "someone else's chat",
                branch: "main", lastSeq: 0, diffStat: nil, updatedAt: Date()),
            on: "peer-mac")
        #expect(store.openHostID == "peer-mac")
        #expect(store.openSessionID == peerSessionID)

        // The device answers the approval this Mac owns while this Mac is mirroring another host.
        try await store.resolveOwnedApproval(approvalID, .allow(), by: "iPhone")

        // It resolved *here*: the local run was unblocked and reported the decision through this
        // Mac's own activity feed. Nothing went to `peer-mac` — there is no path from
        // `resolveOwnedApproval` to a peer send, and the local run could not have continued if the
        // decision had been forwarded instead of applied.
        await waitFor {
            store.activityFeed.contains {
                $0.event.kind == .responded && $0.event.approvalID == approvalID
            }
        }
        let responded = try #require(
            store.activityFeed.first { $0.event.kind == .responded })
        #expect(responded.event.approvalID == approvalID)
        // Resolving never touched the viewer state it deliberately ignores.
        #expect(store.openHostID == "peer-mac")

        // A second answer to the same id is `alreadyResolved` rather than an error about a missing
        // session — the race was simply lost.
        await #expect(throws: WireError.self) {
            try await store.resolveOwnedApproval(approvalID, .allow(), by: "iPhone")
        }
    }

    // MARK: - Command dispatch (§10.11)

    /// Two commands over the real transport entry point: one that runs, one this host deliberately
    /// refuses. Both answer `accepted` first, then a terminal event correlated by request id.
    @Test func dispatcherAnswersEachCommandWithCorrelatedEvents() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(in: project, title: "notes", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        let key = NucleicProjectionSessionKey(
            hostID: store.hostInfo.hostID, sessionID: sessionID)
        let (peer, events) = await openEvents(store)

        // 1. `note` — the one verb that writes into the transcript on a remote's behalf.
        try await send(
            store, .note(session: key, text: "from the phone", icon: nil),
            requestID: "note-1", from: peer)
        let accepted = await event(events, requestID: "note-1") {
            if case .accepted = $0 { return true } else { return false }
        }
        #expect(accepted != nil, "an accepted command is acknowledged before it runs")
        let noteDone = await event(events, requestID: "note-1") {
            if case .completed = $0 { return true } else { return false }
        }
        #expect(noteDone != nil, "the note landed")

        // 2. `export` — refused, with the reason. The projection has no artifact-fetch path yet
        // (§10.11 describes the artifact, §10.15 never draws the transfer), so producing a file the
        // asking device cannot collect would be worse than saying so.
        try await send(store, .export(session: key), requestID: "export-1", from: peer)
        let refusal = await event(events, requestID: "export-1") {
            if case .failed = $0 { return true } else { return false }
        }
        guard case .failed(let message)? = refusal?.event else {
            Issue.record("export was not refused")
            return
        }
        #expect(message.contains("Mac-only"))
    }

    /// A card can be replaced between the projection a phone is looking at and the tap that reaches
    /// here. Acting on the replacement would be the app deciding something the user never saw, so a
    /// stale id fails — and leaves the live card standing.
    @Test func staleCardIDIsRefusedAndLeavesTheCardStanding() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(in: project, title: "shipper", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        let suggestion = AppStore.AutoshipPRSuggestion(
            sessionID: sessionID, projectID: project.id, branch: "nucleic/shipper",
            remote: "origin", commit: "newcommit", proposedBase: "main", createdAt: Date())
        store.publishAutoshipPRSuggestion(suggestion)

        let key = NucleicProjectionSessionKey(
            hostID: store.hostInfo.hostID, sessionID: sessionID)
        let (peer, events) = await openEvents(store)

        // The device echoes the id of a card that has since been superseded.
        try await send(
            store,
            .autoshipPRSuggestion(
                session: key, suggestionID: "\(sessionID.rawValue):oldcommit", action: .dismiss),
            requestID: "stale-1", from: peer)
        let refusal = await event(events, requestID: "stale-1") {
            if case .failed = $0 { return true } else { return false }
        }
        guard case .failed(let message)? = refusal?.event else {
            Issue.record("a stale card id was accepted")
            return
        }
        #expect(message.contains("already been replaced"))
        // The live card was not dismissed by the stale tap.
        #expect(store.autoshipPRSuggestion(for: sessionID)?.identity == suggestion.identity)

        // The current id, by contrast, is honored.
        try await send(
            store,
            .autoshipPRSuggestion(
                session: key, suggestionID: AppStore.autoshipSuggestionID(suggestion.id),
                action: .dismiss),
            requestID: "fresh-1", from: peer)
        let done = await event(events, requestID: "fresh-1") {
            if case .completed = $0 { return true } else { return false }
        }
        #expect(done != nil)
        #expect(store.autoshipPRSuggestion(for: sessionID) == nil)
    }

    /// A peer's "Create Pull Request" runs the owner's open; the card only retires once the PR
    /// exists, as the owner's own card does, so a failed open leaves it up for the retry. The card
    /// it publishes carries what the owner's card shows.
    @Test func failedAutoshipOpenKeepsTheCard() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(in: project, title: "shipper", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        let suggestion = AppStore.AutoshipPRSuggestion(
            sessionID: sessionID, projectID: project.id, branch: "nucleic/shipper",
            remote: "origin", commit: "newcommit", proposedBase: "main", createdAt: Date())
        store.publishAutoshipPRSuggestion(suggestion)
        let facet = AppStore.autoshipPRSuggestionFacet(suggestion)
        #expect(facet.branch == "nucleic/shipper")
        #expect(facet.remote == "origin")
        #expect(facet.commit == "newcommit")
        #expect(facet.proposedBase == "main")

        let key = NucleicProjectionSessionKey(
            hostID: store.hostInfo.hostID, sessionID: sessionID)
        let (peer, events) = await openEvents(store)

        // The test repo has no GitHub remote, so the open fails on the owner.
        try await send(
            store,
            .autoshipPRSuggestion(
                session: key, suggestionID: facet.suggestionID, action: .openPullRequest,
                pullRequest: NucleicPullRequestDraft(title: "Ship", body: "", draft: true)),
            requestID: "open-1", from: peer)
        let reply = await event(events, requestID: "open-1") {
            if case .failed = $0 { return true }
            if case .completed = $0 { return true }
            return false
        }
        guard case .failed? = reply?.event else {
            Issue.record("expected the open to fail without a GitHub remote, got \(String(describing: reply?.event))")
            return
        }
        #expect(store.autoshipPRSuggestion(for: sessionID)?.identity == suggestion.identity)
    }

    /// A command addressed to a *different* Mac is refused at the envelope, before any verb runs —
    /// a device holding several mesh connections must not be able to act on the wrong host by
    /// replaying a request it built for another one. Scope is checked in the same place.
    @Test func misaddressedOrUnscopedCommandIsRefused() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)

        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(in: project, title: "notes", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        let controller = SyncAppMessagePeer(
            deviceID: "iphone-1", deviceName: "iPhone", grantedScope: .control)
        let elsewhere = NucleicProjectionSessionKey(
            hostID: "some-other-mac", sessionID: sessionID)
        await #expect(throws: WireError.self) {
            try await send(
                store, .note(session: elsewhere, text: "wrong host", icon: nil),
                requestID: "misaddressed", from: controller)
        }

        let viewer = SyncAppMessagePeer(
            deviceID: "ipad-1", deviceName: "iPad", grantedScope: .approve)
        let ownKey = NucleicProjectionSessionKey(
            hostID: store.hostInfo.hostID, sessionID: sessionID)
        await #expect(throws: WireError.self) {
            try await send(
                store, .note(session: ownKey, text: "no scope", icon: nil),
                requestID: "unscoped", from: viewer)
        }
    }
}

// MARK: - The session-list fold, off the main actor

/// `projectionPublish` hands the fold to `projectionFoldActor` and publishes what comes back:
/// where the fold runs, how a burst coalesces, which results are dropped, and when an awaitable
/// broadcast, a rebind and the streaming cadence publish. The actor's own coalescing is pinned on
/// Linux in NucleicProjectionTests' `NucleicProjectionFoldActorTests`.
@MainActor
@Suite("AppStore projection fold actor publication", .serialized, .isolatedContainerSettings)
struct AppStoreProjectionFoldActorPublicationTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    /// Folds park in `willFold` while the gate is closed. Open by default.
    final class FoldGate: @unchecked Sendable {
        private let lock = NSLock()
        private var closed = false
        private var entered: [UInt64] = []
        private var parked: [CheckedContinuation<Void, Never>] = []

        func pass(_ generation: UInt64) async {
            await withCheckedContinuation { continuation in
                lock.lock()
                entered.append(generation)
                if closed {
                    parked.append(continuation)
                    lock.unlock()
                } else {
                    lock.unlock()
                    continuation.resume()
                }
            }
        }

        func close() {
            lock.lock()
            closed = true
            lock.unlock()
        }

        func open() {
            lock.lock()
            closed = false
            let waiting = parked
            parked = []
            lock.unlock()
            for continuation in waiting { continuation.resume() }
        }

        var parkedCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return parked.count
        }
    }

    /// The thread every worker-tree construction ran on; the observer runs inside the fold body.
    final class ThreadLog: @unchecked Sendable {
        private let lock = NSLock()
        private var onMain: [Bool] = []

        func record() {
            let main = Thread.isMainThread
            lock.lock()
            onMain.append(main)
            lock.unlock()
        }

        var constructions: Int {
            lock.lock()
            defer { lock.unlock() }
            return onMain.count
        }

        var anyOnMain: Bool {
            lock.lock()
            defer { lock.unlock() }
            return onMain.contains(true)
        }
    }

    private actor Flag {
        private(set) var isSet = false
        func set() { isSet = true }
    }

    private func makeStore(
        gate: FoldGate = FoldGate(), threads: ThreadLog = ThreadLog()
    ) -> AppStore {
        // One level down, not straight under the temporary directory: the store's data root is
        // `transcriptsDir`'s parent, and `sidebar-identity.json` there remembers this Mac's host
        // id across stores and across runs. Shared, the rebind case's id was every later store's
        // `projectionLocalHostID` from its first read, so its rebind had nothing to do.
        let transcriptsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fold-actor-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("transcripts", isDirectory: true)
        let store = AppStore(
            database: try! GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) }),
            transcriptsDir: transcriptsDir, now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { _ in
            ScriptedBackend { e, _ in e.emit(.runFinished(RunFinished(outcome: .completed))) }
        }
        store.projectionFoldActor = NucleicProjectionFoldActor(
            engine: store.projectionEngine,
            workerTreeConstructionObserver: { _ in threads.record() },
            hooks: NucleicProjectionFoldActor.Hooks(
                clock: { ContinuousClock.now }, willFold: { await gate.pass($0) }))
        return store
    }

    private func session(
        _ id: String, title: String = "peer chat", status: SessionStatus = .running,
        pendingApprovals: Int = 0, parent: String? = nil
    ) -> HydrangeaProtocol.SessionSummary {
        HydrangeaProtocol.SessionSummary(
            sessionID: SessionID(rawValue: id), projectID: "peer-project",
            projectName: "Peer Project", backend: .claudeCode, status: status, title: title,
            branch: "nucleic/peer", lastSeq: 1, diffStat: nil,
            pendingApprovalCount: pendingApprovals, updatedAt: t0,
            workerParentSessionID: parent.map(SessionID.init(rawValue:)),
            workerRootSessionID: parent.map(SessionID.init(rawValue:)), createdAt: t0,
            appFacets: NucleicFacetCodec.setting(
                NucleicSessionFacet(orchestra: parent == nil),
                namespace: NucleicFacetNamespace.session))
    }

    /// A ready host with a supervisor and three workers, connected the way a viewer connects one.
    @discardableResult
    private func connect(
        _ store: AppStore, _ hostID: String = "peer-a"
    ) async -> HydrangeaProjectionConnectionID {
        let connection = await store.projectionStore.connect(
            hostID: hostID, hostLabel: "Mac \(hostID)",
            capabilities: WireCapabilities(
                canModifyToolInput: false, allowAlwaysScopes: [],
                canServeTreeApprovals: true, canServeUnifiedProjection: true),
            connectivity: .connected(transport: .lan))
        await store.projectionStore.setPeerFacets(
            NucleicFacetCodec.setting(
                NucleicPeerFacet(), namespace: NucleicFacetNamespace.projection),
            for: hostID, connection: connection)
        await store.projectionStore.replaceSessions(
            [session("\(hostID)-root")]
                + (0..<3).map { session("\(hostID)-w\($0)", parent: "\(hostID)-root") },
            for: hostID, connection: connection)
        return connection
    }

    private func title(_ store: AppStore, _ id: String) -> String? {
        store.projection.sessionRows.first { $0.sessionID.rawValue == id }?.title
    }

    private func waitUntil(
        _ what: String, timeout: Duration = .seconds(5), _ condition: () async -> Bool
    ) async {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
        Issue.record("timed out waiting for \(what)")
    }

    // MARK: (1) off the main actor

    @Test("a publish folds off the main thread and publishes on the main actor")
    func foldNeverRunsOnTheMainActor() async throws {
        let threads = ThreadLog()
        let store = makeStore(threads: threads)
        await connect(store)

        await store.projectionPublish()
        MainActor.assertIsolated()
        #expect(threads.constructions >= 1, "the supervisor's worker tree was built")
        #expect(!threads.anyOnMain, "a worker tree was built on the main thread")
        let published = try #require(store.projectionFoldTelemetry.lastPublication)
        #expect(!published.foldedOnMainThread)
        #expect(published.disposition == .published)
        #expect(store.projection == NucleicProjectionFold.fold(
            rows: await store.projectionStore.snapshot(),
            localHostID: store.projectionLocalHostID,
            overlays: store.projectionOverlaySnapshot(),
            workerTokenTallies: store.projectionWorkerTokenTallies()))
    }

    // MARK: (2) coalescing

    @Test("50 rapid publishes behind a held fold produce one trailing fold of the newest inputs")
    func rapidPublishesCoalesce() async throws {
        let gate = FoldGate()
        let store = makeStore(gate: gate)
        let connection = await connect(store)
        await store.projectionPublish()
        let baseline = await store.projectionFoldActor.statistics
        let firstGeneration = store.projectionFoldGeneration

        gate.close()
        await store.projectionStore.upsertSession(
            session("peer-a-root", title: "t0"), for: "peer-a", connection: connection)
        let held = Task { await store.projectionPublish() }
        await waitUntil("the first fold to park") { gate.parkedCount == 1 }

        var publishes: [Task<Void, Never>] = []
        for index in 1...50 {
            await store.projectionStore.upsertSession(
                session("peer-a-root", title: "t\(index)"), for: "peer-a", connection: connection)
            publishes.append(Task { await store.projectionPublish() })
            let expected = firstGeneration + 1 + UInt64(index)
            await waitUntil("publish \(index) to reach the actor") {
                await store.projectionFoldActor.pendingGeneration == expected
            }
        }
        #expect(store.projectionFoldsInFlight == 2, "one running, one pending — never a backlog")
        gate.open()

        await held.value
        for publish in publishes {
            await publish.value
            // Every caller, superseded or not, returns only once the newest state is published.
            #expect(title(store, "peer-a-root") == "t50")
        }
        let statistics = await store.projectionFoldActor.statistics
        #expect(statistics.folds - baseline.folds == 2, "the held fold and one trailing fold")
        #expect(statistics.superseded - baseline.superseded == 49)
        #expect(statistics.peakPending == 1)
        #expect(statistics.peakRunning == 1)
        #expect(store.projectionFoldsInFlight == 0)
        #expect(store.projectionPublicationWaiters.isEmpty)
    }

    // MARK: (3) unchanged inputs

    @Test("unchanged inputs fold zero times and publish nothing")
    func unchangedInputsFoldZeroTimes() async throws {
        let store = makeStore()
        await connect(store)
        await store.projectionPublish()
        let folds = await store.projectionFoldActor.statistics.folds
        let publications = store.projectionFoldCount
        let skipped = store.projectionFoldTelemetry.window.skipped

        for _ in 0..<5 { await store.projectionPublish() }
        #expect(await store.projectionFoldActor.statistics.folds == folds)
        #expect(await store.projectionFoldActor.statistics.reuses == 0, "skipped before the hop")
        #expect(store.projectionFoldCount == publications)
        #expect(store.projectionFoldTelemetry.window.skipped == skipped + 5)
    }

    // MARK: (4) stale results

    @Test("a result whose generation was overtaken during the fold is dropped; the newer one publishes")
    func staleResultIsDropped() async throws {
        let gate = FoldGate()
        let store = makeStore(gate: gate)
        let connection = await connect(store)
        await store.projectionPublish()
        let publications = store.projectionFoldCount

        gate.close()
        await store.projectionStore.upsertSession(
            session("peer-a-root", title: "folded while overtaken"), for: "peer-a",
            connection: connection)
        let held = Task { await store.projectionPublish() }
        await waitUntil("the fold to park") { gate.parkedCount == 1 }
        // A newer generation publishes while this fold runs (what a rebind's staged
        // publication does): the held result is now older than what is on screen.
        store.projectionFoldGeneration += 1
        store.projectionAcceptedFoldGeneration = store.projectionFoldGeneration
        gate.open()
        await held.value

        #expect(store.projectionFoldTelemetry.lastPublication?.disposition == .stale)
        #expect(store.projectionFoldCount == publications, "a stale result is never assigned")
        #expect(title(store, "peer-a-root") == "peer chat")

        // The next request carries the same inputs; the actor hands its fold back unfolded and
        // this time it is current, so it publishes.
        let folds = await store.projectionFoldActor.statistics.folds
        await store.projectionPublish()
        #expect(store.projectionFoldTelemetry.lastPublication?.disposition == .published)
        #expect(store.projectionFoldTelemetry.lastPublication?.folded == false)
        #expect(await store.projectionFoldActor.statistics.folds == folds)
        #expect(title(store, "peer-a-root") == "folded while overtaken")
    }

    // MARK: (5) awaitable broadcasts

    @Test("an awaitable broadcast resolves only after its revision is published")
    func awaitableBroadcastWaitsForPublication() async throws {
        let gate = FoldGate()
        let store = makeStore(gate: gate)
        let connection = await connect(store)
        await store.projectionPublish()

        gate.close()
        await store.projectionStore.upsertSession(
            session("peer-a-late", title: "late"), for: "peer-a", connection: connection)
        let returned = Flag()
        let waiter = Task {
            await store.projectionAwaitLocalApplication(store.projectionLocalApplicationSequence)
            await returned.set()
        }
        await waitUntil("the waiter's fold to park") { gate.parkedCount == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!(await returned.isSet), "returned before publication")
        #expect(title(store, "peer-a-late") == nil)

        gate.open()
        await waiter.value
        #expect(await returned.isSet)
        #expect(title(store, "peer-a-late") == "late")
        #expect(store.projectionFoldTelemetry.lastPublication?.trigger == .waiter)
    }

    // MARK: (6) rebind

    @Test("a rebind's staged fold runs on the actor and swaps the new id in atomically")
    func rebindStagedFoldPublishesAtomically() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let gate = FoldGate()
        let threads = ThreadLog()
        let store = makeStore(gate: gate, threads: threads)
        store.startUnifiedProjection()
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(in: project, title: "here", prompt: "go")
        await store.awaitOpenSessionSettled()
        await waitUntil("the local row") {
            store.projection.sessionRows.contains { $0.sessionID == sessionID }
        }
        let before = try #require(store.projectionConnectedLocalHostID)
        try #require(before != "rebound-local-host", "the store started under the rebind's target id")

        gate.close()
        store.syncHostID = "rebound-local-host"
        let rebind = Task { _ = await store.projectionLocalBinding() }
        await waitUntil("the staged fold to park", timeout: .seconds(10)) {
            store.projectionRebindPublicationToken != nil && gate.parkedCount >= 1
        }
        // Held mid-fold: the old generation is still the whole published picture.
        let rows = store.projection.sessionRows
        #expect(rows.contains { $0.hostID == before && $0.sessionID == sessionID })
        #expect(!rows.contains { $0.hostID == "rebound-local-host" })

        gate.open()
        await rebind.value
        let after = store.projection.sessionRows
        #expect(store.projectionConnectedLocalHostID == "rebound-local-host")
        #expect(after.contains { $0.hostID == "rebound-local-host" && $0.sessionID == sessionID })
        #expect(!after.contains { $0.hostID == before }, "both generations never show together")
        #expect(store.projectionRebindPublicationToken == nil)
        #expect(!threads.anyOnMain)
    }

    @Test("an awaitable broadcast behind a held rebind returns once its row is published under the new id")
    func waiterBehindARebindHoldReturns() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let gate = FoldGate()
        let store = makeStore(gate: gate)
        store.startUnifiedProjection()
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(in: project, title: "here", prompt: "go")
        await store.awaitOpenSessionSettled()
        await waitUntil("the local row") {
            store.projection.sessionRows.contains { $0.sessionID == sessionID }
        }
        let before = try #require(store.projectionConnectedLocalHostID)
        let rebound = "rebound-\(UUID().uuidString)"

        gate.close()
        store.syncHostID = rebound
        await waitUntil("the staged fold to park", timeout: .seconds(10)) {
            store.projectionRebindPublicationToken != nil && gate.parkedCount >= 1
        }

        // Applied behind the rebind (every local write rebinds first), then awaited: the waiter
        // must neither return under the hold nor wait on a generation the hold never settles.
        let sequence = store.projectionApplyLocalBroadcast(
            .sessionUpdated(session("late-local", title: "late")))
        let returned = Flag()
        let waiter = Task {
            await store.projectionAwaitLocalApplication(sequence)
            await returned.set()
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!(await returned.isSet), "returned while the rebind still held publication")
        #expect(title(store, "late-local") == nil)
        #expect(!store.projection.sessionRows.contains { $0.hostID == rebound })

        gate.open()
        await waiter.value
        let rows = store.projection.sessionRows
        #expect(rows.contains { $0.hostID == rebound && $0.sessionID.rawValue == "late-local" })
        #expect(rows.contains { $0.hostID == rebound && $0.sessionID == sessionID })
        #expect(!rows.contains { $0.hostID == before })
        #expect(store.projectionRebindPublicationToken == nil)
        #expect(store.projectionPublicationWaiters.isEmpty)
        #expect(store.projectionFoldsInFlight == 0)
    }

    // MARK: (7) cadence and immediate flushes

    @Test("streaming folds wait out the cadence; an immediate trigger cuts the wait short")
    func cadenceAndImmediateFlush() async throws {
        let store = makeStore()
        let connection = await connect(store)
        await store.projectionPublish()
        store.projectionFoldMinimumInterval = .seconds(30)
        let folds = await store.projectionFoldActor.statistics.folds

        await store.projectionStore.upsertSession(
            session("peer-a-root", title: "streamed"), for: "peer-a", connection: connection)
        store.projectionScheduleFold(.storeChange)
        try await Task.sleep(for: .milliseconds(150))
        #expect(store.projectionFoldScheduled, "a streaming fold waits out the interval")
        #expect(await store.projectionFoldActor.statistics.folds == folds)
        #expect(title(store, "peer-a-root") == "peer chat")

        store.projectionScheduleFold(.approval)
        await waitUntil("the immediate flush") { title(store, "peer-a-root") == "streamed" }
        #expect(await store.projectionFoldActor.statistics.folds == folds + 1)
        #expect(store.projectionFoldTelemetry.lastPublication?.trigger == .approval)
        #expect(!store.projectionFoldScheduled)
    }

    @Test("a continuous stream folds at most every interval, and never starves")
    func continuousStreamIsPacedNotStarved() async throws {
        let store = makeStore()
        let connection = await connect(store)
        await store.projectionPublish()
        store.projectionFoldMinimumInterval = .milliseconds(100)
        let folds = await store.projectionFoldActor.statistics.folds

        let start = ContinuousClock.now
        var index = 0
        while ContinuousClock.now - start < .milliseconds(1_000) {
            index += 1
            await store.projectionStore.upsertSession(
                session("peer-a-root", title: "s\(index)"), for: "peer-a", connection: connection)
            store.projectionScheduleFold(.storeChange)
            try await Task.sleep(for: .milliseconds(5))
        }
        let streamed = await store.projectionFoldActor.statistics.folds - folds
        // ~100+ requests over one second: paced to ≤ 10 a second (plus the leading fold), yet
        // folding throughout rather than only once the stream stops.
        #expect(streamed <= 12, "\(streamed) folds in one second of streaming")
        #expect(streamed >= 4, "the stream starved the fold: \(streamed)")
        #expect(store.projectionFoldTelemetry.window.coalesced > 0)

        // The trailing fold carries the last inputs.
        await waitUntil("the trailing fold") { title(store, "peer-a-root") == "s\(index)" }
    }

    @Test("a local summary that only streams is paced; completion and approval counts flush")
    func localSummaryTriggerClassification() async throws {
        let store = makeStore()
        let hostID = store.projectionLocalHostID
        let connection = await store.projectionStore.connect(
            hostID: hostID, hostLabel: "This Mac",
            capabilities: WireCapabilities(
                canModifyToolInput: false, allowAlwaysScopes: [],
                canServeTreeApprovals: true, canServeUnifiedProjection: true),
            connectivity: .connected(transport: .lan))
        await store.projectionStore.setPeerFacets(
            NucleicFacetCodec.setting(
                NucleicPeerFacet(), namespace: NucleicFacetNamespace.projection),
            for: hostID, connection: connection)
        await store.projectionStore.replaceSessions(
            [session("mine")], for: hostID, connection: connection)
        await store.projectionPublish()
        #expect(store.projection.sessionRows.contains { $0.sessionID.rawValue == "mine" })

        func trigger(_ summary: HydrangeaProtocol.SessionSummary) -> NucleicProjectionFoldTrigger {
            store.projectionFoldTrigger(for: .sessionUpdated(summary))
        }
        #expect(trigger(session("mine", title: "still streaming")) == .summaryStream)
        #expect(trigger(session("mine", status: .finished)) == .completion)
        #expect(trigger(session("mine", pendingApprovals: 1)) == .approval)
        #expect(trigger(session("brand-new")) == .action)
    }
}

// MARK: - The sidebar's presentation snapshot, across real publications

/// `projectionPublish` derives `sidebarPresentation` beside `projection` and assigns it only when it
/// differs. A transcript batch advances `projection` (the row's `lastSeq` and `updatedAt` move) and
/// must leave the snapshot — and every view observing it — alone; a title, status, favorite or
/// archive change must not. The snapshot's own equality is pinned in `SidebarPresentationSnapshotTests`.
@MainActor
@Suite("AppStore sidebar presentation publication", .serialized, .isolatedContainerSettings)
struct AppStoreSidebarPresentationPublicationTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    /// Set by an `onChange` closure, which is `@Sendable`.
    private final class Fired: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func fire() { lock.lock(); value = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// `projectionAnswering` marks the loopback as having folded once, which is what lets the
    /// bridged reads (Recents, project pools) answer from the projection rather than the pre-fold
    /// fallback — a peer-only fixture has no local loopback to do it.
    private func makeStore(projectionAnswering: Bool = true) -> AppStore {
        let transcriptsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sidebar-presentation-\(UUID().uuidString)", isDirectory: true)
        let store = AppStore(
            database: try! GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) }),
            transcriptsDir: transcriptsDir, now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { _ in
            ScriptedBackend { e, _ in e.emit(.runFinished(RunFinished(outcome: .completed))) }
        }
        store.projectionLocalReady = projectionAnswering
        return store
    }

    private func session(
        _ id: String, title: String = "peer chat", status: SessionStatus = .running,
        lastSeq: UInt64 = 1, updatedAt: Date? = nil, favorite: Bool = false,
        archived: Bool = false, parent: String? = nil
    ) -> HydrangeaProtocol.SessionSummary {
        HydrangeaProtocol.SessionSummary(
            sessionID: SessionID(rawValue: id), projectID: "peer-project",
            projectName: "Peer Project", backend: .claudeCode, status: status, title: title,
            branch: "nucleic/peer", lastSeq: lastSeq, diffStat: nil, favorite: favorite,
            archived: archived, updatedAt: updatedAt ?? t0,
            workerParentSessionID: parent.map(SessionID.init(rawValue:)),
            workerRootSessionID: parent.map(SessionID.init(rawValue:)), createdAt: t0,
            appFacets: NucleicFacetCodec.setting(
                NucleicSessionFacet(orchestra: parent == nil),
                namespace: NucleicFacetNamespace.session))
    }

    /// A ready peer holding one supervisor and two of its workers.
    @discardableResult
    private func connect(
        _ store: AppStore, _ hostID: String = "peer-a"
    ) async -> HydrangeaProjectionConnectionID {
        let connection = await store.projectionStore.connect(
            hostID: hostID, hostLabel: "Mac \(hostID)",
            capabilities: WireCapabilities(
                canModifyToolInput: false, allowAlwaysScopes: [],
                canServeTreeApprovals: true, canServeUnifiedProjection: true),
            connectivity: .connected(transport: .lan))
        await store.projectionStore.setPeerFacets(
            NucleicFacetCodec.setting(
                NucleicPeerFacet(), namespace: NucleicFacetNamespace.projection),
            for: hostID, connection: connection)
        await store.projectionStore.replaceSessions(
            [session("\(hostID)-root")]
                + (0..<2).map { session("\(hostID)-w\($0)", parent: "\(hostID)-root") },
            for: hostID, connection: connection)
        return connection
    }

    private func recentTitle(_ store: AppStore, _ id: String = "peer-a-root") -> String? {
        store.sidebarPresentation.recents.first { $0.sessionID.rawValue == id }?.title
    }

    private func waitUntil(
        _ what: String, timeout: Duration = .seconds(10), _ condition: () async -> Bool
    ) async {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("timed out waiting for \(what)")
    }

    @Test("a publication derives the snapshot in the same turn as the projection")
    func snapshotFollowsPublication() async throws {
        let store = makeStore()
        await connect(store)
        await store.projectionPublish()

        #expect(recentTitle(store) == "peer chat", "the peer's chat reached the Recent block")
        #expect(!store.sidebarPresentation.recents.contains { $0.sessionID.rawValue == "peer-a-w0" },
                "a worker never gets a sidebar row")
        #expect(store.sidebarPresentationAssignments >= 1)
        let row = try #require(store.sidebarPresentation.recents.first)
        #expect(row.hostID == "peer-a", "origin-qualified: a peer's chat keeps its host")
        #expect(row.rowID == "peer-a-peer-a-root")
        #expect(row.projected?.hostID == "peer-a")
    }

    @Test("a transcript batch advances the projection and leaves the snapshot assignment count alone")
    func proseOnlyBatchDoesNotAssignTheSnapshot() async throws {
        let store = makeStore()
        let connection = await connect(store)
        await store.projectionPublish()
        let snapshot = store.sidebarPresentation
        let assignments = store.sidebarPresentationAssignments
        let folds = store.projectionFoldCount
        let projectionFired = Fired()
        let snapshotFired = Fired()
        withObservationTracking { _ = store.projection } onChange: { projectionFired.fire() }
        withObservationTracking { _ = store.sidebarPresentation } onChange: { snapshotFired.fire() }

        // A streamed batch: the row's lastSeq and updatedAt move on every event; nothing a
        // sidebar row draws does.
        for event in 1...25 {
            await store.projectionStore.upsertSession(
                session(
                    "peer-a-root", lastSeq: UInt64(1 + event),
                    updatedAt: t0.addingTimeInterval(Double(event))),
                for: "peer-a", connection: connection)
            await store.projectionPublish()
        }

        #expect(store.projectionFoldCount == folds + 25, "projection advanced on every event")
        #expect(store.projection.sessionRow(
            NucleicProjectionSessionKey(
                hostID: "peer-a", sessionID: SessionID(rawValue: "peer-a-root")))?.lastSeq == 26)
        #expect(projectionFired.isSet, "the contrast: observers of `projection` are invalidated")
        #expect(store.sidebarPresentationAssignments == assignments)
        #expect(!snapshotFired.isSet, "no observer of the snapshot was invalidated")
        #expect(store.sidebarPresentation == snapshot)
    }

    @Test("a title, status, favorite or archive change assigns the snapshot and invalidates its observers")
    func meaningfulChangesAssignTheSnapshot() async throws {
        let store = makeStore()
        let connection = await connect(store)
        await store.projectionPublish()

        func publish(_ summary: HydrangeaProtocol.SessionSummary) async {
            await store.projectionStore.upsertSession(summary, for: "peer-a", connection: connection)
            await store.projectionPublish()
        }
        func assertAssigns(_ what: String, _ summary: HydrangeaProtocol.SessionSummary) async {
            let before = store.sidebarPresentationAssignments
            let fired = Fired()
            withObservationTracking { _ = store.sidebarPresentation } onChange: { fired.fire() }
            await publish(summary)
            #expect(store.sidebarPresentationAssignments == before + 1, "\(what) assigns once")
            #expect(fired.isSet, "\(what) invalidates the snapshot's observers")
        }

        await assertAssigns("a title change", session("peer-a-root", title: "renamed", lastSeq: 2))
        #expect(recentTitle(store) == "renamed")
        // `.awaitingApproval` rather than `.finished`: a peer chat finishing also lights this
        // viewer's own unseen dot, a second (correct) assignment this step isn't about.
        await assertAssigns(
            "a status change",
            session("peer-a-root", title: "renamed", status: .awaitingApproval, lastSeq: 3))
        #expect(store.sidebarPresentation.recents.first?.status == .awaitingApproval)
        await assertAssigns(
            "a favorite toggle",
            session(
                "peer-a-root", title: "renamed", status: .awaitingApproval, lastSeq: 4,
                favorite: true))
        #expect(store.sidebarPresentation.recents.first?.favorite == true)
        await assertAssigns(
            "archiving",
            session(
                "peer-a-root", title: "renamed", status: .awaitingApproval, lastSeq: 5,
                favorite: true, archived: true))
        #expect(recentTitle(store) == nil, "an archived chat leaves the Recent block")
    }

    @Test("the detail view's lookups follow the same rule")
    func lookupsAreAssignedOnlyWhenTheyChange() async throws {
        let store = makeStore()
        let connection = await connect(store)
        await store.projectionPublish()

        let root = SessionID(rawValue: "peer-a-root")
        #expect(store.workerParentSummary(root, on: "peer-a")?.title == "peer chat")
        #expect(store.workerParentSummary(root, on: "some-other-host") == nil)

        let fired = Fired()
        withObservationTracking { _ = store.projectionLookups } onChange: { fired.fire() }
        // The parent streaming does not move the worker-parent lookup...
        await store.projectionStore.upsertSession(
            session("peer-a-root", status: .awaitingApproval, lastSeq: 40, updatedAt: t0 + 30),
            for: "peer-a", connection: connection)
        await store.projectionPublish()
        #expect(!fired.isSet)
        // ...renaming it does.
        await store.projectionStore.upsertSession(
            session("peer-a-root", title: "supervisor", status: .awaitingApproval, lastSeq: 41),
            for: "peer-a", connection: connection)
        await store.projectionPublish()
        #expect(fired.isSet)
        #expect(store.workerParentSummary(root, on: "peer-a")?.title == "supervisor")
    }

    @Test("an input the fold does not carry re-derives the snapshot, and the watch re-arms itself")
    func inputsOutsideTheFoldRefreshTheSnapshot() async throws {
        let store = makeStore()
        await connect(store)
        await store.projectionPublish()
        #expect(store.sidebarPresentationTrackingArmed, "a publication arms the watch")

        var last = store.sidebarPresentationLastRefreshAt
        for round in 1...3 {
            // The Sessions tab's project-order baseline: observable store state the derivation
            // reads and no fold ever carries.
            store.sidebarProjectActivity = ["local-p\(round)": t0]
            await waitUntil("refresh \(round)") { store.sidebarPresentationLastRefreshAt != last }
            last = store.sidebarPresentationLastRefreshAt
            #expect(store.sidebarPresentationTrackingArmed, "the watch is one-shot and re-armed")
        }
    }

    @Test("a local project's chats arrive in its section, pre-sorted, with Control resolved")
    func sectionsFollowALocalProject() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(projectionAnswering: false)
        store.startUnifiedProjection()
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(in: project, title: "here", prompt: "go")
        await store.awaitOpenSessionSettled()

        await waitUntil("the project's section to hold the chat") {
            store.sidebarPresentation.sections
                .first { $0.project.id == project.id }?
                .active.contains { $0.sessionID == sessionID } == true
        }
        let section = try #require(
            store.sidebarPresentation.sections.first { $0.project.id == project.id })
        let row = try #require(section.active.first { $0.sessionID == sessionID })
        #expect(row.hostID == nil, "this Mac's chat keeps the local origin marker")
        #expect(row.rowID == "local-\(sessionID.rawValue)")
        #expect(row.hasProjectedRow)
        #expect(store.isNucleicControlledProject(project.id) == project.isNucleicControlled)
        // The row's project is the project the section is for.
        #expect(row.project?.id == project.id)
    }
}
