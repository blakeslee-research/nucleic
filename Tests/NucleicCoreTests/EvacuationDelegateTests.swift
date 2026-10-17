import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTestSupport
import HydrangeaTransfer

@testable import HydrangeaNode
@testable import NucleicCore

/// The app side of "Evacuate this Mac": how the store's session state maps onto the node's
/// generic candidate fields (`AppStore: HydrangeaEvacuationDelegate`), and that the bulk hand-off
/// rebuilt on `node.evacuate` makes the same moves it made on the old per-session path.
@MainActor
@Suite("Evacuation delegate", .serialized, .isolatedContainerSettings, .serializedHydrangeaNodeOverride)
struct EvacuationDelegateTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeProject() -> Project {
        Project(
            id: .generate(), name: "demo", rootPath: "/repos/demo", defaultBranch: "main",
            defaultBackend: .claudeCode, worktreeBase: nil, setupScript: nil, setupPolicy: .warn,
            createdAt: now)
    }

    private func makeSession(
        projectID: ProjectID, status: SessionStatus = .awaitingInput
    ) -> Session {
        Session(
            id: .generate(), projectID: projectID, backend: .claudeCode, backendSessionID: "be-1",
            title: "chat", status: status, worktreePath: "/wt/x", branch: "nucleic/x",
            baseSHA: "abc123", model: "opus", effort: "high", lastSeq: 7,
            transcriptPath: "/nonexistent/transcript.jsonl", createdAt: now, updatedAt: now)
    }

    private func descriptor(_ project: Project) -> ProjectDescriptor {
        ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: nil, normalizedRemote: nil,
            defaultBranch: "main")
    }

    private func candidate(
        _ session: Session, project: Project, parent: Bool = false,
        repoShapeReject: TransferRejectReason? = nil, ship: ShipStatus? = nil,
        typing: Bool = false, bytes: Int64 = 0
    ) -> HydrangeaEvacuationCandidate {
        AppStore.evacuationCandidate(
            from: EvacuationSessionFacts(session: session, project: project, isParentOfLiveChild: parent),
            descriptor: descriptor(project), repoShapeReject: repoShapeReject, shipStatus: ship,
            composerEditing: typing, payloadBytes: bytes)
    }

    // MARK: The mapping

    @Test func aQuiescentSessionMapsToAnEligibleCandidate() {
        let project = makeProject()
        let session = makeSession(projectID: project.id)
        let mapped = candidate(session, project: project, bytes: 4096)

        #expect(mapped.sessionID == session.id)
        #expect(mapped.projectDescriptor.projectID == project.id)
        #expect(mapped.backend == .claudeCode)
        #expect(TransferClassifier.sourceReject(mapped.eligibility) == nil)
        #expect(mapped.repoShapeReject == nil)
        #expect(mapped.estimatedPayloadBytes == 4096)
        #expect(mapped.startedLocally)
        #expect(!mapped.postTurnPipelineBusy)
        #expect(!mapped.composerDraftActive)
        #expect(!mapped.hasUnshippedWork)
        #expect(mapped.shardResidencyByHost.isEmpty)
        #expect(HydrangeaEvacuationPlanner.rejection(of: mapped) == nil)
    }

    @Test func theEligibilityFactsAreTheTransferEnginesOwn() {
        let project = makeProject()
        var midTurn = makeSession(projectID: project.id, status: .running)
        #expect(HydrangeaEvacuationPlanner.rejection(of: candidate(midTurn, project: project)) == .notQuiescent)

        midTurn.status = .awaitingApproval
        #expect(candidate(midTurn, project: project).eligibility.hasTurnInFlight)

        var noWorktree = makeSession(projectID: project.id)
        noWorktree.worktreePath = nil
        #expect(HydrangeaEvacuationPlanner.rejection(of: candidate(noWorktree, project: project)) == .noWorktree)

        var child = makeSession(projectID: project.id)
        child.parentSessionID = SessionID(rawValue: "parent")
        #expect(HydrangeaEvacuationPlanner.rejection(of: candidate(child, project: project)) == .nestedOrParent)

        let parent = makeSession(projectID: project.id)
        #expect(HydrangeaEvacuationPlanner.rejection(
            of: candidate(parent, project: project, parent: true)) == .nestedOrParent)

        // The repo-shape verdict follows the engine's own reason.
        #expect(HydrangeaEvacuationPlanner.rejection(
            of: candidate(parent, project: project, repoShapeReject: .lfsRepo)) == .lfsRepo)
    }

    @Test func theGenericFlagsComeFromTheAppsState() {
        let project = makeProject()
        var session = makeSession(projectID: project.id)

        // Post-turn pipeline: queued or merging in the merge queue is "busy"; finished is not.
        #expect(candidate(session, project: project, ship: .queued(position: 0)).postTurnPipelineBusy)
        #expect(candidate(session, project: project, ship: .merging).postTurnPipelineBusy)
        #expect(!candidate(session, project: project, ship: .merged(commit: "abc")).postTurnPipelineBusy)
        #expect(!candidate(session, project: project, ship: .conflicted(["a"])).postTurnPipelineBusy)

        // A follow-up being typed is a hold; it does not change eligibility.
        let typing = candidate(session, project: project, typing: true)
        #expect(typing.composerDraftActive)
        #expect(HydrangeaEvacuationPlanner.holds(of: typing) == [.composerDraft])

        // Unshipped work: a diff against the base, or commits ahead of it.
        session.diffStat = DiffStat(filesChanged: 2, added: 3, removed: 1)
        #expect(candidate(session, project: project).hasUnshippedWork)
        session.diffStat = .empty
        #expect(!candidate(session, project: project).hasUnshippedWork)
        session.ahead = 2
        #expect(candidate(session, project: project).hasUnshippedWork)

        // Started Here: an evacuation moves these too (unlike rebalance); an arrival is not.
        #expect(candidate(session, project: project).startedLocally)
        session.arrivedFromDeviceID = "host-B"
        #expect(!candidate(session, project: project).startedLocally)
    }

    @Test func aMidTurnSessionWithAStepCapableBackendIsPlannedNotStranded() {
        let project = makeProject()
        let session = makeSession(projectID: project.id, status: .running)
        func mapped(stepCapable: Bool) -> HydrangeaEvacuationCandidate {
            AppStore.evacuationCandidate(
                from: EvacuationSessionFacts(
                    session: session, project: project, isParentOfLiveChild: false,
                    supportsStepBoundaries: stepCapable),
                descriptor: descriptor(project), repoShapeReject: nil, shipStatus: nil,
                composerEditing: false, payloadBytes: 0)
        }
        let capable = mapped(stepCapable: true)
        #expect(capable.eligibility.canHandOffAtStep)
        #expect(HydrangeaEvacuationPlanner.rejection(of: capable) == nil)
        // Without the backend capability the session still waits for its turn to finish.
        #expect(HydrangeaEvacuationPlanner.rejection(of: mapped(stepCapable: false)) == .notQuiescent)
        // A quiescent session does not ask for a step handoff.
        let idle = candidate(makeSession(projectID: project.id), project: project)
        #expect(!idle.eligibility.stepHandoffRequested)
    }

    @Test func everyStrandReasonHasWordsOfItsOwn() {
        let reasons: [HydrangeaStrandReason] = [
            .notQuiescent, .nestedOrParent, .noWorktree, .shallowRepo, .partialClone, .lfsRepo,
            .submoduleRepo, .noRefuge, .refusedEverywhere, .pipelineBusy, .transferFailed,
            .cancelled, .inFlight, .budget, .windDownFailed, .sleep,
            HydrangeaStrandReason(.nvrsion),
        ]
        let messages = reasons.map(AppStore.evacuationStrandMessage)
        // None fell through to the raw-value fallback, and no two read the same.
        #expect(messages.allSatisfy { !$0.contains("could not be moved") })
        #expect(Set(messages).count == messages.count)
        #expect(AppStore.evacuationStrandMessage(HydrangeaStrandReason(rawValue: "newer"))
            .contains("newer"))
    }

    @Test func theSummaryNamesWhatMovedAndWhatStayed() {
        #expect(AppStore.evacuationSummary(moved: 5, stranded: 1, cancelled: false) == "5 moved, 1 stranded")
        #expect(AppStore.evacuationSummary(moved: 3, stranded: 0, cancelled: false) == "3 moved")
        #expect(AppStore.evacuationSummary(moved: 0, stranded: 2, cancelled: false) == "2 stranded")
        #expect(AppStore.evacuationSummary(moved: 0, stranded: 0, cancelled: false) == "Nothing to move")
        #expect(AppStore.evacuationSummary(moved: 2, stranded: 3, cancelled: true)
            == "Cancelled: 2 moved, 3 left here")
    }

    // MARK: Through the store

    private func quiesced(
        _ fixture: AppStoreHydrangeaFixture, titles: [String]
    ) async throws -> (Project, [SessionID]) {
        let project = try #require(await fixture.store.addProject(
            name: "demo", rootPath: fixture.repo.root, defaultBranch: "main"))
        var ids: [SessionID] = []
        for title in titles {
            ids.append(try await fixture.store.createSession(
                in: fixture.store.project(project.id)!, title: title, prompt: "go"))
        }
        // A mid-turn session is not movable; wait for every turn to settle.
        let settled = await hydrangeaEventually(timeout: .seconds(10)) {
            await fixture.store.evacuationCandidates(scope: .all)
                .allSatisfy { !$0.eligibility.hasTurnInFlight }
        }
        #expect(settled)
        return (project, ids)
    }

    private func startFixtureNode(
        _ runtime: AppHydrangeaNodeRuntime
    ) async throws -> (AppStoreHydrangeaFixture, HydrangeaNode) {
        runtime.installOverride()
        let fixture = try await AppStoreHydrangeaFixture(backendFactory: { session in
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: ["Write"])))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        })
        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        return (fixture, try #require(fixture.store.hydrangeaNode))
    }

    @Test func theStoreOffersEveryLiveSessionAndHonorsScopeAndArchive() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }
        let (fixture, _) = try await startFixtureNode(runtime)
        defer { fixture.cleanup() }
        let (_, ids) = try await quiesced(fixture, titles: ["one", "two"])

        let all = await fixture.store.evacuationCandidates(scope: .all)
        #expect(Set(all.map(\.sessionID)) == Set(ids))
        #expect(all.allSatisfy { HydrangeaEvacuationPlanner.rejection(of: $0) == nil })
        #expect(all.allSatisfy { $0.startedLocally })
        #expect(await fixture.store.evacuationCandidates(scope: .sessions([ids[0]])).map(\.sessionID) == [ids[0]])
        #expect(await fixture.store.evacuationCandidates(scope: .sessions([])).isEmpty)

        await fixture.store.setSessionArchived(ids[0], true)
        #expect(await fixture.store.evacuationCandidates(scope: .all).map(\.sessionID) == [ids[1]])
        await fixture.store.stopSyncServer()
    }

    @Test func aSessionWithNowhereToGoStaysListedAsTransferable() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }
        let (fixture, node) = try await startFixtureNode(runtime)
        defer { fixture.cleanup() }
        let (_, ids) = try await quiesced(fixture, titles: ["one", "two"])

        // No peer is in the mesh, so the plan strands both as `noRefuge`; the bulk hand-off still
        // lists them, because that is a fact about the mesh and not about the sessions.
        let plan = await node.evacuationPlan(HydrangeaEvacuationRequest(scope: .all))
        #expect(plan.stranded.map(\.stranded) == [.noRefuge, .noRefuge])
        #expect(Set(await fixture.store.transferableSessions().map(\.id)) == Set(ids))
        await fixture.store.stopSyncServer()
    }

    @Test func theBulkHandoffMakesTheSameMovesAsBefore() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }
        let (fixture, _) = try await startFixtureNode(runtime)
        defer { fixture.cleanup() }
        let (project, ids) = try await quiesced(fixture, titles: ["one", "two", "three"])

        let held = fixture.store.descriptor(for: project)
        let studio = MeshDispatchScorer.Candidate(
            hostID: "studio",
            presence: RunnerPresence(
                hostName: "Studio", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
                activeSessionCount: 0, backends: [.claudeCode], projects: [held],
                updatedAt: now),
            live: true, canAcknowledgeDispatch: true, canReceiveSessionTransfer: true)
        let moves = MoveRecorder()

        // The old path moved the requested sessions one at a time, in the order given, each to
        // the chosen peer, and counted them. The new one must ask the engine for the same moves.
        let result = await HydrangeaNode.$evacuationTransferOperation.withValue({ _, request in
            await moves.record(request.sessionID, to: request.destinationDeviceID)
            return .committed(TransferCompletion(
                transferID: "t-\(request.sessionID.rawValue)", sessionID: request.sessionID,
                destinationDeviceID: request.destinationDeviceID, tombstonedAt: Date()))
        }) {
            await HydrangeaNode.$evacuationRefugeSource.withValue({ _ in [studio] }) {
                await fixture.store.moveSessionsToPeer(Array(ids.prefix(2)), to: "studio", label: "Studio")
            }
        }

        #expect(result.moved == 2)
        #expect(result.failed == 0)
        #expect(fixture.store.lastError == nil)
        let recorded = await moves.all
        #expect(Set(recorded.map(\.0)) == Set(ids.prefix(2)))
        #expect(recorded.allSatisfy { $0.1 == "studio" })
        // The session that was not asked for is left alone.
        #expect(!recorded.map(\.0).contains(ids[2]))
        await fixture.store.stopSyncServer()
    }

    @Test func aRefusedMoveRollsUpIntoOneLastError() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }
        let (fixture, _) = try await startFixtureNode(runtime)
        defer { fixture.cleanup() }
        let (_, ids) = try await quiesced(fixture, titles: ["one"])

        // The peer the user named is not in the mesh: the row strands, and the hand-off reports
        // it as one failure in the same words as before ("Couldn't hand off to …").
        let result = await HydrangeaNode.$evacuationRefugeSource.withValue({ _ in [] }) {
            await fixture.store.moveSessionsToPeer(ids, to: "ghost-device", label: "Studio")
        }
        #expect(result.moved == 0)
        #expect(result.failed == 1)
        let message = try #require(fixture.store.lastError)
        #expect(message.hasPrefix("Couldn't hand off to Studio."))
        #expect(message.contains("No other Mac can take it right now"))
        await fixture.store.stopSyncServer()
    }
}

private actor MoveRecorder {
    private(set) var all: [(SessionID, String)] = []
    func record(_ id: SessionID, to host: String) { all.append((id, host)) }
}
