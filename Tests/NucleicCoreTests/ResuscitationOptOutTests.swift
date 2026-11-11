import Foundation
import Testing
import HydrangeaMesh
import HydrangeaTransfer
import HydrangeaNode

@testable import NucleicCore

/// AGENT_RESUSCITATION decision 5 (a per-project opt-out) and the "Resuscitated from" wording,
/// the ship tail of §10 item 2.
@Suite("Resuscitation opt-out and provenance")
struct ResuscitationOptOutPolicyTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: Advertising

    @Test func aRescuableSessionPublishesItsStamp() {
        #expect(
            ResuscitationPolicy.publishedOwnership(
                sessionMovedAway: false, localDeviceID: "dev-A", generation: 3,
                projectOptedOut: false)
                == SessionOwnership(ownerDeviceID: "dev-A", generation: 3))
        #expect(
            ResuscitationPolicy.publishedOwnership(
                sessionMovedAway: false, localDeviceID: "dev-A", generation: nil,
                projectOptedOut: false)
                == .baseline(ownerDeviceID: "dev-A"))
    }

    @Test func anOptedOutProjectPublishesNoStamp() {
        #expect(
            ResuscitationPolicy.publishedOwnership(
                sessionMovedAway: false, localDeviceID: "dev-A", generation: 3,
                projectOptedOut: true) == nil)
    }

    @Test func aMovedSessionOrAnUnknownDevicePublishesNoStamp() {
        #expect(
            ResuscitationPolicy.publishedOwnership(
                sessionMovedAway: true, localDeviceID: "dev-A", generation: 1,
                projectOptedOut: false) == nil)
        #expect(
            ResuscitationPolicy.publishedOwnership(
                sessionMovedAway: false, localDeviceID: nil, generation: 1,
                projectOptedOut: false) == nil)
    }

    /// A peer's ledger drops a candidate the moment its owner republishes the summary without a
    /// stamp, so turning the opt-out on withdraws the offer rather than only blocking new ones.
    @Test func aConnectedPeerDropsACandidateWhoseStampWasWithdrawn() {
        func summary(stamped: Bool) -> WireSessionSummary {
            WireSessionSummary(
                sessionID: SessionID(rawValue: "s1"), projectID: "p1", projectName: "P",
                backend: .claudeCode, status: .awaitingInput, title: "t", branch: "b",
                lastSeq: 1, diffStat: nil, updatedAt: now,
                ownership: stamped ? SessionOwnership(ownerDeviceID: "dev-A", generation: 1) : nil)
        }
        let known = [
            SessionID(rawValue: "s1"): HydrangeaResuscitationCandidate(
                summary: summary(stamped: true), observedAt: now)!
        ]
        let withdrawn = HydrangeaResuscitationLedger.reconcile(
            peers: [HydrangeaResuscitationPeerView(
                deviceID: "dev-A", connected: true, listed: true,
                sessions: [summary(stamped: false)])],
            known: known, now: now)
        #expect(withdrawn.removals == [SessionID(rawValue: "s1")])
        #expect(withdrawn.upserts.isEmpty)
    }

    // MARK: Wording

    @Test func anArrivalReadsResuscitatedFromOnlyWhenItWas() {
        #expect(ResuscitationProvenance.arrivalLabel(from: "Studio", byResuscitation: true)
            == "Resuscitated from Studio")
        #expect(ResuscitationProvenance.arrivalLabel(from: "Studio", byResuscitation: false)
            == "Arrived from Studio")
    }

    @Test func theFeedHeadlineFollowsTheDetailMarker() {
        #expect(
            ResuscitationProvenance.feedHeadline(
                counterpartHostName: "Studio", detail: ResuscitationProvenance.feedDetail)
                == "Resuscitated from Studio")
        #expect(ResuscitationProvenance.feedHeadline(counterpartHostName: "Studio", detail: nil)
            == "Arrived from Studio")
        #expect(ResuscitationProvenance.feedHeadline(counterpartHostName: nil, detail: nil)
            == "Arrived from another Mac")
        #expect(
            ResuscitationProvenance.feedHeadline(
                counterpartHostName: nil, detail: ResuscitationProvenance.feedDetail)
                == "Resuscitated from another Mac")
    }

    @Test func onlyTheResuscitatorsTransferIDsCount() {
        #expect(ResuscitationProvenance.isResuscitation(transferID: "resuscitate-abc"))
        #expect(!ResuscitationProvenance.isResuscitation(transferID: "transfer-abc"))
        #expect(!ResuscitationProvenance.isResuscitation(transferID: UUID().uuidString))
    }
}

@Suite("Resuscitation opt-out persistence")
struct ResuscitationOptOutPersistenceTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeProject(optedOut: Bool = false) -> Project {
        Project(
            id: .generate(), name: "demo", rootPath: "/repos/demo", defaultBranch: "main",
            resuscitationOptOut: optedOut, defaultBackend: .claudeCode, worktreeBase: nil,
            setupScript: nil, setupPolicy: .warn, createdAt: now)
    }

    private func arrival(
        _ sessionID: SessionID, in projectID: ProjectID, transferID: String
    ) -> TransferDestinationActivation {
        let root = URL(fileURLWithPath: "/repos/demo")
        return TransferDestinationActivation(
            manifest: TransferStagedSessionManifest(
                transferID: transferID, sourceDeviceID: "host-B",
                record: SessionTransferRecord(
                    sessionID: sessionID, backend: .claudeCode, backendSessionID: nil,
                    title: "Arrived", branch: "nucleic/arrived", baseSHA: "base",
                    model: nil, effort: nil, lastSeq: 0, createdAt: now, ownerGeneration: nil),
                project: TransferDestinationProject(
                    projectID: projectID, root: root, defaultBranch: "main",
                    worktreeBase: root.appendingPathComponent("worktrees"),
                    transcriptsRoot: root.appendingPathComponent("transcripts")),
                worktree: TransferStagedWorktree(
                    path: root.appendingPathComponent("arrived"),
                    branch: "nucleic/arrived", baseSHA: "base"),
                transcriptURL: root.appendingPathComponent("arrived.jsonl"),
                payloads: [], effectiveBackendSessionID: nil, nativeTranscriptPath: nil,
                revertEpoch: 0, stagedAt: now),
            status: .idle, activatedAt: now)
    }

    @Test func aProjectIsRescuableUntilItOptsOut() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let rescuable = makeProject()
        let optedOut = makeProject(optedOut: true)
        try await store.saveProject(rescuable)
        try await store.saveProject(optedOut)
        let loaded = try await store.loadProjects()
        #expect(loaded.first { $0.id == rescuable.id }?.resuscitationOptOut == false)
        #expect(loaded.first { $0.id == optedOut.id }?.resuscitationOptOut == true)

        var flipped = rescuable
        flipped.resuscitationOptOut = true
        try await store.saveProject(flipped)
        #expect(try await store.loadProjects().first { $0.id == rescuable.id }?
            .resuscitationOptOut == true)
    }

    @Test func aResuscitationArrivalIsMarkedAndATransferIsNot() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let project = makeProject()
        try await store.saveProject(project)
        let resuscitated = SessionID(rawValue: "resuscitated")
        let transferred = SessionID(rawValue: "transferred")
        try await store.activateDestination(
            arrival(resuscitated, in: project.id, transferID: "resuscitate-resuscitated"))
        try await store.activateDestination(
            arrival(transferred, in: project.id, transferID: "transfer-1"))

        let a = try #require(try await store.loadSession(id: resuscitated))
        #expect(a.arrivedByResuscitation)
        #expect(a.arrivedFromDeviceID == "host-B")
        let b = try #require(try await store.loadSession(id: transferred))
        #expect(!b.arrivedByResuscitation)
        #expect(b.arrivedFromDeviceID == "host-B")
    }
}

@MainActor
@Suite("Resuscitation opt-out through the store", .serialized, .isolatedContainerSettings)
struct ResuscitationOptOutStoreTests {
    @Test func optingAProjectOutWithdrawsItsSessionsAndBlocksRebuildingThemHere() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let makeBackend: @Sendable (Session) -> any AgentBackend = { session in
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: wtPath, toolNames: [])))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        let db = try GRDBMetadataStore(path: nil)
        let store = AppStore(
            database: db, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }, backendFactory: makeBackend)
        store.hydrangeaOwnerDeviceIDProvider.install("dev-A")
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let id = try await store.createSession(in: project, title: "rescuable-chat")

        // Rescuable by default: the stamp is published, and nothing blocks a rebuild here.
        #expect(!store.projectOptsOutOfResuscitation(project.id))
        #expect(await store.sessionSummaries().first { $0.sessionID == id }?.ownership
            == .baseline(ownerDeviceID: "dev-A"))
        let candidate = HydrangeaResuscitationCandidate(
            summary: WireSessionSummary(
                sessionID: SessionID(rawValue: "peer-chat"), projectID: project.id.rawValue,
                projectName: "demo", backend: .claudeCode, status: .awaitingInput, title: "t",
                branch: "b", lastSeq: 0, diffStat: nil, updatedAt: Date(),
                ownership: SessionOwnership(ownerDeviceID: "dev-B", generation: 1)),
            observedAt: Date())!
        #expect(await store.resuscitationEligibility(candidate) == .eligible)

        // Opting out stops advertising, persists, and blocks a rebuild of the project here.
        await store.setProjectResuscitationOptOut(project.id, optedOut: true)
        #expect(store.projectOptsOutOfResuscitation(project.id))
        #expect(await store.sessionSummaries().first { $0.sessionID == id }?.ownership == nil)
        #expect(try await db.loadProjects().first { $0.id == project.id }?
            .resuscitationOptOut == true)
        #expect(await store.resuscitationEligibility(candidate) == .optedOut)

        // Turning it back on restores both.
        await store.setProjectResuscitationOptOut(project.id, optedOut: false)
        #expect(await store.sessionSummaries().first { $0.sessionID == id }?.ownership
            == .baseline(ownerDeviceID: "dev-A"))
        #expect(await store.resuscitationEligibility(candidate) == .eligible)
    }
}
