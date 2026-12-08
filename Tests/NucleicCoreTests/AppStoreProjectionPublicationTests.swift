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

    // MARK: - Readiness (§10.7)

    // MARK: - Owner-side approval resolution (§10.5)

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

}
