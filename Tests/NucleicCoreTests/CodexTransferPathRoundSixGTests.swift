// H3 landing 1, round 6g, W5 (.orchestra-notes/h3-6g-w5.md), review RD: RD6f-8 (H3-D146: a standby copy of a Codex rollout
// may be refreshed where THIS process placed that path for that session, and never replaces a file it did not place),
// RD-T1 (the step handoff's placement is recorded for its transfer) and RD-T2 (the tombstone condition at the call site).
// Every test goes through the store's own call sites (`standbyStaging`'s placement closure, `stepHandoffPayloadDestination`),
// not only the static rules. The Codex home is a fresh folder under the temporary directory, bound with the DEBUG
// task-local `AppStore.CodexHomeTestOverride.testCodexHome`: never `~/.codex`. The data root is the trait's own.
#if DEBUG && !os(Windows)
import Foundation
import HydrangeaNode
import HydrangeaProtocol
import HydrangeaTransfer
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore

@MainActor
@Suite("H3 round 6g (W5): Codex rollouts placed by the store's own call sites", .serialized,
    .isolatedContainerSettings, .hostGitTestTrust)
struct CodexTransferPathRoundSixGTests {
    private static let thread = "01a11dc6-5adf-7b42-be22-7ed16e3e3521"
    private static let fileName = "rollout-2026-10-08T23-08-21-\(thread).jsonl"
    private static let honest = "sessions/2026/10/08/\(fileName)"
    private static let now = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: RD6f-8: the standby placement

    /// RD6f-8: the node asks for a standby copy's placement again on every lane change. The first placement creates the
    /// file (the node then writes the copy); the second, for the same session and thread, is allowed to refresh it.
    /// Fails with `replacing = false` in `standbyStaging`'s Codex branch (round 6f's create-only rule): the second
    /// placement is nil and the standby copy stays at its first version.
    @Test func aStandbyCopyIsRefreshedWhereThisAppPlacedIt() async throws {
        let fixture = try W5GCodexFixture()
        defer { fixture.remove() }
        let store = w5gMakeStore(fixture)
        let project = try #require(await store.addProject(
            name: "w5g standby", rootPath: fixture.project, defaultBranch: "main"))
        let session = SessionID(rawValue: "w5g-standby-\(UUID().uuidString.prefix(8).lowercased())")
        let namespace = try #require(UUID(uuidString: project.id.rawValue))
        let staging = await AppStore.CodexHomeTestOverride.$testCodexHome.withValue(fixture.home) {
            await store.standbyStaging(project: namespace, session: session, branch: nil)
        }
        let placement = try #require(staging)

        let first = try #require(placement.nativePlacement(Self.honest))
        #expect(first.backendSessionID == Self.thread)
        #expect(first.url.lastPathComponent == Self.fileName)
        #expect(first.url.path.hasPrefix(fixture.home + "/"))
        try Data("the first standby copy\n".utf8).write(to: first.url)  // what the node writes there

        let second = placement.nativePlacement(Self.honest)
        #expect(second?.url == first.url)
        #expect(second?.backendSessionID == Self.thread)
        #expect(CodexStandbyRollouts.shared.placed(path: first.url.path, session: session))
    }

    /// The rule's other side, through the same closure: a rollout already there that this process's standby placement did
    /// not create (a live local session's own) is never replaced: the placement is nil and the file keeps its content. A
    /// pin (round 6f refused it too; the fix must not open it).
    @Test func aStandbyNeverReplacesAFileItDidNotPlace() async throws {
        let fixture = try W5GCodexFixture()
        defer { fixture.remove() }
        let rollout = try fixture.writeRollout("the local session's own rollout\n")
        let store = w5gMakeStore(fixture)
        let project = try #require(await store.addProject(
            name: "w5g local", rootPath: fixture.project, defaultBranch: "main"))
        let session = SessionID(rawValue: "w5g-local-\(UUID().uuidString.prefix(8).lowercased())")
        let namespace = try #require(UUID(uuidString: project.id.rawValue))
        let staging = await AppStore.CodexHomeTestOverride.$testCodexHome.withValue(fixture.home) {
            await store.standbyStaging(project: namespace, session: session, branch: nil)
        }
        let placement = try #require(staging)
        #expect(placement.nativePlacement(Self.honest) == nil)
        #expect(placement.nativePlacement(Self.honest) == nil)
        #expect(try String(contentsOf: rollout, encoding: .utf8) == "the local session's own rollout\n")
    }

    /// The registry itself: by session and by the path's bytes, a later record of a path replaces the earlier one, bounded
    /// with the oldest dropped. An instance of the test's own.
    @Test func theStandbyRegistryIsPerSessionAndBounded() {
        let registry = CodexStandbyRollouts()
        let a = SessionID(rawValue: "a")
        let b = SessionID(rawValue: "b")
        registry.record(path: "/h/sessions/x-\u{E9}.jsonl", session: a)
        #expect(registry.placed(path: "/h/sessions/x-\u{E9}.jsonl", session: a))
        #expect(!registry.placed(path: "/h/sessions/x-\u{E9}.jsonl", session: b))
        #expect(!registry.placed(path: "/h/sessions/x-e\u{301}.jsonl", session: a))  // another spelling: other bytes
        registry.record(path: "/h/sessions/x-\u{E9}.jsonl", session: b)
        #expect(registry.count == 1)
        #expect(!registry.placed(path: "/h/sessions/x-\u{E9}.jsonl", session: a))
        for index in 0..<(CodexStandbyRollouts.limit + 3) {
            registry.record(path: "/h/\(index)", session: a)
        }
        #expect(registry.count == CodexStandbyRollouts.limit)
        #expect(!registry.placed(path: "/h/0", session: a))
        #expect(registry.placed(path: "/h/\(CodexStandbyRollouts.limit + 2)", session: a))
    }

    // MARK: RD-T1, RD-T2: the step handoff's placement

    /// RD-T1: a step handoff's rollout item, through `stepHandoffPayloadDestination`: the destination is returned, and the
    /// transfer is recorded with that thread for `continueAfterHandoff` (`CodexPlacedRollouts.shared`). Fails with the
    /// `record(transferID:threadID:)` line removed (AppStore+Transfer.swift, `stepHandoffPayloadDestination`): nothing to
    /// take, so the resume would drop the rollout path.
    @Test func aPlacedRolloutIsRecordedForItsTransfer() async throws {
        let fixture = try W5GCodexFixture()
        defer { fixture.remove() }
        let store = w5gMakeStore(fixture)
        let project = try #require(await store.addProject(
            name: "w5g handoff", rootPath: fixture.project, defaultBranch: "main"))
        let transferID = "w5g-transfer-\(UUID().uuidString)"
        let request = try fixture.request(
            transferID: transferID, sourceDeviceID: "peer-a", sessionID: SessionID(rawValue: "w5g-arriving"),
            projectID: project.id, thread: Self.thread, relative: Self.honest)
        let destination = await AppStore.CodexHomeTestOverride.$testCodexHome.withValue(fixture.home) {
            await store.stepHandoffPayloadDestination(request)
        }
        let placed = try #require(destination)
        #expect(placed.lastPathComponent == Self.fileName)
        #expect(placed.path.hasPrefix(fixture.home + "/"))
        #expect(CodexPlacedRollouts.shared.take(transferID: transferID) == Self.thread)
    }

    /// RD-T2: this device's row of the arriving session is the tombstone of a session moved to peer P, and holds that
    /// thread; the same rollout is offered by peer Q. The existing file stays and nothing is returned. Offered by P, the
    /// replacement is allowed (the session's own earlier copy coming back). Fails if the call site passes the row's
    /// `movedToDeviceID` as `offeringDeviceID` (AppStore+Transfer.swift, `stepHandoffPayloadDestination`): Q's offer then
    /// replaces the file.
    @Test func aTombstoneMovedToAnotherPeerIsNotReplaced() async throws {
        let fixture = try W5GCodexFixture()
        defer { fixture.remove() }
        let rollout = try fixture.writeRollout("this device's copy\n")
        let store = w5gMakeStore(fixture)
        let project = try #require(await store.addProject(
            name: "w5g tombstone", rootPath: fixture.project, defaultBranch: "main"))
        let sessionID = SessionID(rawValue: "w5g-moved-\(UUID().uuidString.prefix(8).lowercased())")
        try await store.database.saveSession(Session(
            id: sessionID, projectID: project.id, backend: .codex, backendSessionID: Self.thread,
            title: "w5g moved away", transcriptPath: fixture.path("moved.jsonl"), archived: true,
            movedToDeviceID: "peer-p", movedAt: Self.now, createdAt: Self.now, updatedAt: Self.now))

        let fromQ = "w5g-from-q-\(UUID().uuidString)"
        let requestFromQ = try fixture.request(
            transferID: fromQ, sourceDeviceID: "peer-q", sessionID: sessionID, projectID: project.id,
            thread: Self.thread, relative: Self.honest)
        let refused = await AppStore.CodexHomeTestOverride.$testCodexHome.withValue(fixture.home) {
            await store.stepHandoffPayloadDestination(requestFromQ)
        }
        #expect(refused == nil)
        #expect(CodexPlacedRollouts.shared.take(transferID: fromQ) == nil)
        #expect(try String(contentsOf: rollout, encoding: .utf8) == "this device's copy\n")

        let fromP = "w5g-from-p-\(UUID().uuidString)"
        let requestFromP = try fixture.request(
            transferID: fromP, sourceDeviceID: "peer-p", sessionID: sessionID, projectID: project.id,
            thread: Self.thread, relative: Self.honest)
        let allowed = await AppStore.CodexHomeTestOverride.$testCodexHome.withValue(fixture.home) {
            await store.stepHandoffPayloadDestination(requestFromP)
        }
        #expect(allowed?.lastPathComponent == Self.fileName)
        #expect(CodexPlacedRollouts.shared.take(transferID: fromP) == Self.thread)
    }
}

// MARK: - Helpers

/// A temporary folder (in `realpath`'s spelling) holding a stand-in Codex home (`home`, for `~/.codex`) and a project
/// folder; removed by the test.
private struct W5GCodexFixture {
    let base: String

    var home: String { base + "/home/.codex" }
    var project: String { base + "/project" }

    init() throws {
        let made = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-6g-w5-codex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        guard let resolved = realpath(made, nil) else { throw CocoaError(.fileNoSuchFile) }
        base = String(cString: resolved)
        free(resolved)
        try FileManager.default.createDirectory(atPath: base + "/home/.codex", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: base + "/project", withIntermediateDirectories: true)
    }

    func path(_ relative: String) -> String { base + "/" + relative }

    /// Writes `contents` at the honest rollout path below `home`, as a file that was there before any placement.
    func writeRollout(_ contents: String) throws -> URL {
        let url = URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("sessions/2026/10/08/rollout-2026-10-08T23-08-21-01a11dc6-5adf-7b42-be22-7ed16e3e3521.jsonl")
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
        return url
    }

    /// A step handoff's `codex-step-rollout` item request from `sourceDeviceID`, for `sessionID` carrying `thread`.
    func request(
        transferID: String, sourceDeviceID: String, sessionID: SessionID, projectID: ProjectID, thread: String,
        relative: String
    ) throws -> HydrangeaStepHandoffPayloadRequest {
        let metadata = try JSONEncoder().encode(
            AppStore.CodexStepRolloutMetadata(relativePath: relative, byteLength: 9, sha256: nil))
        return HydrangeaStepHandoffPayloadRequest(
            transferID: transferID, sourceDeviceID: sourceDeviceID,
            record: SessionTransferRecord(
                sessionID: sessionID, backend: .codex, backendSessionID: thread, title: "w5g step",
                branch: "nucleic/w5g-step", baseSHA: "base", model: nil, effort: nil, lastSeq: 1,
                createdAt: Date(timeIntervalSince1970: 1_700_000_000)),
            project: TransferDestinationProject(
                projectID: projectID, root: URL(fileURLWithPath: project), defaultBranch: "main",
                worktreeBase: URL(fileURLWithPath: project + "/.nucleic/worktrees"),
                transcriptsRoot: URL(fileURLWithPath: path("transcripts"))),
            worktree: URL(fileURLWithPath: project + "/.nucleic/worktrees/w5g-step"),
            item: TransferBackendPayloadDescriptor(
                itemID: TransferBackendPayloadSource.codexStepRolloutItemID, backendID: .codex, payloadVersion: 1,
                metadata: metadata, restoresBackendSession: true, byteCount: 9, sha256: "unused", chunkCount: 1))
    }

    func remove() { try? FileManager.default.removeItem(atPath: base) }
}

/// A store over an in-memory database, with an idle backend and transcripts in the fixture's folder.
@MainActor
private func w5gMakeStore(_ fixture: W5GCodexFixture) -> AppStore {
    AppStore(
        database: try! GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(),
        transcriptsDir: URL(fileURLWithPath: fixture.path("transcripts"), isDirectory: true)
    ) { _ in ScriptedBackend { _, _ in } }
}
#endif
