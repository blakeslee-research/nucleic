import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaMesh
import HydrangeaNode

@testable import NucleicCore

/// B6 in the app: the summary's standby comes from the node's per-session election (the
/// "Standby Mac" pinning it), and a resuscitation's `.lane` code source goes through
/// `restoreResuscitatedLane`, with the shards behind it.
@Suite("Hydrangea warm standby (B6)", .serialized, .serializedHydrangeaNodeOverride)
@MainActor
struct HydrangeaResuscitationTests {
    @Test("the published standby is the elected one, never this Mac, a moved chat or an opted-out project")
    func publishedStandbyRule() {
        typealias Store = AppStore
        #expect(Store.publishedStandbyDeviceID(
            elected: "standby-mac", localDeviceID: "this-mac", movedAway: false) == "standby-mac")
        #expect(Store.publishedStandbyDeviceID(
            elected: nil, localDeviceID: "this-mac", movedAway: false) == nil)
        #expect(Store.publishedStandbyDeviceID(
            elected: "", localDeviceID: "this-mac", movedAway: false) == nil)
        #expect(Store.publishedStandbyDeviceID(
            elected: "this-mac", localDeviceID: "this-mac", movedAway: false) == nil)
        #expect(Store.publishedStandbyDeviceID(
            elected: "standby-mac", localDeviceID: "this-mac", movedAway: true) == nil)
        #expect(Store.publishedStandbyDeviceID(
            elected: "standby-mac", localDeviceID: "this-mac", movedAway: false,
            optedOut: true) == nil)
    }

    private static func summary(_ id: SessionID, standby: String?) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: id, projectID: "p1", projectName: "demo", backend: .claudeCode,
            status: .awaitingInput, title: "t", branch: "nucleic/t", lastSeq: 1, diffStat: nil,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            ownership: SessionOwnership(ownerDeviceID: "owner-mac", generation: 1),
            standbyDeviceID: standby)
    }

    @Test("the monitor's designated backup is the covering standby, else the one the owner named")
    func designatedBackupRule() {
        let id = SessionID(rawValue: "s")
        let named = Self.summary(id, standby: "standby-mac")
        // The evidence's answer (the named standby when it covers the session) wins.
        #expect(AppStore.designatedBackup(covering: "covering-mac", summary: named) == "covering-mac")
        // Not covering: the owner's last stamp still names who was elected.
        #expect(AppStore.designatedBackup(covering: nil, summary: named) == "standby-mac")
        #expect(AppStore.designatedBackup(covering: "", summary: named) == "standby-mac")
        // Nobody named: the policy's backup applies (nil here).
        #expect(AppStore.designatedBackup(covering: nil, summary: Self.summary(id, standby: nil)) == nil)
        #expect(AppStore.designatedBackup(covering: nil, summary: Self.summary(id, standby: "")) == nil)
    }

    @Test("before the election runs for a chat, the node answers the Standby Mac pin")
    func theNodeAnswersThePinForAChatNotYetElected() async throws {
        AppStore.hydrangeaNodeServerDependenciesOverride = { _, live in live }
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let node = store.hydrangeaNodeForStart(additionalListeners: [])
        let chat = SessionID(rawValue: "not-elected")
        #expect(node.electedStandby(for: chat) == nil)
        store.setHydrangeaStandbyDevice("standby-mac")
        #expect(await hydrangeaEventually { node.electedStandby(for: chat) == "standby-mac" })
        store.setHydrangeaStandbyDevice(nil)
        #expect(await hydrangeaEventually { node.electedStandby(for: chat) == nil })
        // This Mac owns no live chat in the fixture: the election has nothing to stand by for.
        #expect(await store.standbySessions().isEmpty)
    }

    @Test("with no standby lane held here, the .lane code source answers nil and the shards restore")
    func noLaneMeansTheShards() async throws {
        AppStore.hydrangeaNodeServerDependenciesOverride = { _, live in live }
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let node = store.hydrangeaNodeForStart(additionalListeners: [])
        let worktree = URL(fileURLWithPath: fixture.repo.root)
            .appendingPathComponent(".nucleic/worktrees/lane-chat", isDirectory: true)
        let restored = await store.restoreResuscitatedLane(
            node: node,
            request: HydrangeaLaneRestoreRequest(
                projectRoot: URL(fileURLWithPath: fixture.repo.root),
                sessionID: SessionID(rawValue: "lane-chat"), worktree: worktree,
                branch: "nucleic/lane-chat", ownerGeneration: 1, rollBackToCheckpoint: true,
                nativePlacement: nil))
        #expect(restored == nil)
        #expect(!FileManager.default.fileExists(atPath: worktree.path))
    }
}

/// B7 in the app: what the resuscitator decided about the interrupted step reaches the store
/// through `HydrangeaResuscitationRedoDelegate`. A re-run goes through A5's step resume
/// (`SessionController.resumeAfterHandoff`); an ask is listed in `pendingResuscitationRedos`
/// with a note in the chat, and nothing runs until the user answers.
@Suite("Hydrangea takeover redo (B7)", .serialized, .serializedHydrangeaNodeOverride)
@MainActor
struct HydrangeaResuscitationRedoTests {
    private static func checkpoint(_ id: SessionID) -> AgentStepCheckpoint {
        AgentStepCheckpoint(
            sessionID: id, backend: .claudeCode, turn: .init(turnIndex: 1, nativeTurnID: nil),
            stepIndex: 4,
            native: .init(
                backendSessionID: "native-1", relativePath: nil, byteLength: nil, sha256: nil,
                boundary: .claudeDeferMarker(toolUseID: "call_5")),
            pendingToolCall: nil, pendingApprovals: [],
            worktree: .init(path: "/dead/worktree", branch: nil, headCommit: nil,
                            uncommittedDigest: nil),
            resume: .init(model: nil, effort: nil, autoApprove: false, sandbox: nil),
            createdAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    private static func redo(
        _ id: SessionID, _ action: HydrangeaRedoDecision.Action,
        reasons: [HydrangeaRedoReason] = []
    ) -> HydrangeaResuscitationRedo {
        HydrangeaResuscitationRedo(
            sessionID: id, ownerDeviceID: "dead-mac",
            decision: HydrangeaRedoDecision(
                action: action, after: HydrangeaRedoStep(turn: 1, step: 4),
                steps: [HydrangeaRedoStep(turn: 1, step: 5)], reasons: reasons),
            checkpoint: checkpoint(id), nativeTranscriptPath: nil, worktreePath: "/tmp")
    }

    private func notes(_ store: AppStore, _ id: SessionID) async -> [String] {
        guard let controller = await store.remoteController(for: id) else { return [] }
        let path = await controller.snapshot.session.transcriptPath
        let events = (try? TranscriptReader(url: URL(fileURLWithPath: path)).read().events) ?? []
        return events.compactMap { if case .note(let note) = $0.kind { note.text } else { nil } }
    }

    private func session(_ fixture: AppStoreHydrangeaFixture) async throws -> SessionID {
        let project = try #require(await fixture.store.addProject(
            name: "redo-project", rootPath: fixture.repo.root, defaultBranch: "main"))
        return try await fixture.store.createSession(
            in: project, title: "Interrupted chat", prompt: "", startRun: false)
    }

    @Test("the reasons read as one clause")
    func reasonText() {
        #expect(ResuscitationRedoPrompt.describe([.networkReach]) == "it reached the network")
        #expect(ResuscitationRedoPrompt.describe([.networkReach, .outsideWorktreeWrite])
            == "it reached the network and it wrote outside its worktree")
        #expect(ResuscitationRedoPrompt.describe([.networkReach, .credentialRead, .traceUnavailable])
            == "it reached the network, it read a credential and the trace can't show what it did")
        #expect(ResuscitationRedoPrompt.describe([]) == "the trace can't show what it did")
    }

    @Test("an ask lists the chat, notes why, and runs nothing until the user answers")
    func askWaitsForTheUser() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let id = try await session(fixture)
        var cues: [ChatStatusSound] = []
        store.chatStatusSoundHook = { cues.append($0) }

        await store.resuscitatedSessionRedo(Self.redo(id, .ask, reasons: [.networkReach]))
        let prompt = try #require(store.pendingResuscitationRedos.first)
        #expect(store.pendingResuscitationRedos.count == 1)
        #expect(prompt.sessionID == id)
        #expect(prompt.title == "Interrupted chat")
        #expect(prompt.step == 5)
        #expect(prompt.reasons == [.networkReach])
        #expect(prompt.previousOwnerDeviceID == "dead-mac")
        #expect(cues == [.blocked])
        #expect(await notes(store, id).contains { $0.contains("It was not re-run because it reached the network") })
        let controller = try #require(await store.remoteController(for: id))
        #expect(await controller.snapshot.session.status != .running)

        // Asking again for the same chat replaces the prompt rather than stacking it.
        await store.resuscitatedSessionRedo(Self.redo(id, .ask, reasons: [.traceUnavailable]))
        #expect(store.pendingResuscitationRedos.map(\.reasons) == [[.traceUnavailable]])

        await store.answerResuscitationRedo(id, rerun: false)
        #expect(store.pendingResuscitationRedos.isEmpty)
        #expect(await notes(store, id).last == "Resumed without re-running step 5. Send a message to carry on.")
        #expect(await controller.snapshot.session.status != .running)
    }

    @Test("a re-run goes through A5's step resume, and a refusing backend is noted")
    func rerunTakesTheStepResumePath() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let id = try await session(fixture)

        await store.resuscitatedSessionRedo(Self.redo(id, .rerun))
        #expect(store.pendingResuscitationRedos.isEmpty)
        #expect(await notes(store, id).contains { $0.contains("so step 5 is being re-run") })
        // The fixture's scripted backend has no step resume: `resume(at:)` refuses before
        // anything runs, which proves the re-run reached it, and the chat waits for the user.
        #expect(await hydrangeaEventually {
            await notes(store, id).contains {
                $0.contains("Step 5 could not be re-run here") && $0.contains("step checkpoint")
            }
        })
    }

    @Test("a chat that moved on since it asked is not re-run from the old checkpoint")
    func aChatThatMovedOnIsNotRerun() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let id = try await session(fixture)

        await store.resuscitatedSessionRedo(Self.redo(id, .ask, reasons: [.outsideWorktreeWrite]))
        let controller = try #require(await store.remoteController(for: id))
        await controller.note("something happened since")
        await store.answerResuscitationRedo(id, rerun: true)
        #expect(store.pendingResuscitationRedos.isEmpty)
        let last = await notes(store, id).last
        #expect(last == "Step 5 was not re-run: the chat has moved on since it was interrupted.")
    }

    @Test("an answer for a chat with no prompt does nothing")
    func answerWithoutPrompt() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let id = try await session(fixture)
        let before = await notes(fixture.store, id)
        await fixture.store.answerResuscitationRedo(id, rerun: true)
        #expect(await notes(fixture.store, id) == before)
    }
}
