import Foundation
import NucleicProjection
import HydrangeaProtocol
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
