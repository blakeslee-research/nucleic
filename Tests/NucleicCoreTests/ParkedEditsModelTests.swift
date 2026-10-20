import Foundation
import Testing
import HydrangeaNode
import HydrangeaProtocol

@testable import NucleicCore

/// The parked-edit panel's model and its disk scanner (B5 phase 4's status surface), plus the
/// redo-ask transcript card's prompt wording (B7), which shares this file with the other operator
/// surfaces.
@Suite("Parked edits model")
struct ParkedEditsModelTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let projectA = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
    private let projectB = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!

    private func edit(
        _ path: String, in project: UUID, ago: TimeInterval, copies: Int = 1, holder: String? = nil,
        asked: TimeInterval? = nil
    ) -> ParkedEdit {
        ParkedEdit(
            projectUUID: project, path: path, since: now.addingTimeInterval(-ago), copies: copies,
            holder: holder, lastAsked: asked.map { now.addingTimeInterval(-$0) })
    }

    @Test("ages read as just now, seconds, minutes, hours and days")
    func ageText() {
        func text(_ seconds: TimeInterval) -> String {
            ParkedEditsModel.ageText(since: now.addingTimeInterval(-seconds), now: now)
        }
        #expect(text(0) == "just now")
        #expect(text(-30) == "just now")
        #expect(text(4) == "just now")
        #expect(text(45) == "45 s ago")
        #expect(text(60) == "1 min ago")
        #expect(text(12 * 60 + 5) == "12 min ago")
        #expect(text(3 * 3600) == "3 h ago")
        #expect(text(2 * 86_400) == "2 d ago")
    }

    @Test("rows split the path, group by project and put the newest first")
    func groupingAndOrder() {
        let model = ParkedEditsModel.make(
            edits: [
                edit("src/old.swift", in: projectA, ago: 600),
                edit("README.md", in: projectB, ago: 30),
                edit("src/new.swift", in: projectA, ago: 45),
            ],
            projectNames: [projectA: "Alpha", projectB: "Beta"], capabilities: .none, now: now)
        #expect(model.count == 3)
        #expect(model.headline == "3 parked edits in 2 projects")
        #expect(model.groups.map(\.projectName) == ["Beta", "Alpha"])
        let alpha = model.groups[1].rows
        #expect(alpha.map(\.fileName) == ["new.swift", "old.swift"])
        #expect(alpha[0].directory == "src")
        #expect(alpha[0].sinceText == "set aside 45 s ago")
        #expect(model.groups[0].rows[0].directory == "")
    }

    @Test("the lock reads waiting when unknown and names the holder when the node says")
    func lockAndRetryText() {
        let model = ParkedEditsModel.make(
            edits: [
                edit("a.txt", in: projectA, ago: 10),
                edit("b.txt", in: projectA, ago: 20, copies: 3, holder: "dev-2", asked: 9),
            ],
            projectNames: [projectA: "Alpha"], capabilities: .none,
            holderName: { $0 == "dev-2" ? "Studio" : $0 }, now: now)
        let rows = model.groups[0].rows
        #expect(rows[0].lockText == "waiting for the lock")
        #expect(rows[0].retryText == nil)
        #expect(rows[0].copiesText == nil)
        #expect(rows[1].lockText == "held by Studio")
        #expect(rows[1].retryText == "asked again 9 s ago")
        #expect(rows[1].copiesText == "3 copies kept")
    }

    @Test("a write-back conflict shows its lease, grantor and op, and is not a lock wait")
    func leaseProvenance() {
        let lease = ParkedEditLease(
            leaseID: UUID(uuidString: "1EA5E000-0000-4000-8000-0000000000C4")!,
            grantorDeviceID: "studio-id", opSeq: 57)
        var parked = edit("Sources/App/main.swift", in: projectA, ago: 10, holder: "studio-id")
        parked.lease = lease
        let model = ParkedEditsModel.make(
            edits: [parked, edit("other.txt", in: projectA, ago: 20, holder: "studio-id")],
            projectNames: [projectA: "Alpha"],
            capabilities: ParkedEditsCapabilities(canRetry: true, canDiscard: true, knowsLockState: true),
            holderName: { $0 == "studio-id" ? "Studio" : $0 }, now: now)
        let rows = model.groups[0].rows
        // The leased conflict: the owner's version stays; the guest's came from the grantor's lease.
        #expect(rows[0].lockText == "your version is in the worktree")
        #expect(rows[0].leaseText == "guest version from Studio's workspace (lease 1EA5E000, op 57)")
        // A lock park is as before, with no lease line.
        #expect(rows[1].lockText == "held by Studio")
        #expect(rows[1].leaseText == nil)
        #expect(model.footnote.contains("guest version from another Mac's workspace"))
        let plain = ParkedEditsModel.make(
            edits: [edit("other.txt", in: projectA, ago: 20)], projectNames: [:],
            capabilities: .none, now: now)
        #expect(!plain.footnote.contains("guest version"))
    }

    @Test("an unnamed project reads as unknown, and an empty list is empty")
    func unknownProjectAndEmpty() {
        let model = ParkedEditsModel.make(
            edits: [edit("a", in: projectA, ago: 1)], projectNames: [:], capabilities: .none, now: now)
        #expect(model.groups[0].projectName == "Unknown project")
        let empty = ParkedEditsModel.make(edits: [], projectNames: [:], capabilities: .none, now: now)
        #expect(empty.isEmpty)
        #expect(empty.headline == "No parked edits")
        #expect(ParkedEditsModel.make(
            edits: [edit("a", in: projectA, ago: 1)], projectNames: [:], capabilities: .none, now: now)
            .headline == "1 parked edit in 1 project")
    }

    @Test("without the node's own view the footnote says it cannot tell a granted lock, and the actions are off")
    func capabilitiesDecideTheNotes() {
        let disk = ParkedEditsModel.make(edits: [], projectNames: [:], capabilities: .none, now: now)
        #expect(disk.footnote.contains("can't yet tell whether the lock has been granted"))
        #expect(disk.actionsNote == "Retry and Discard are available once the node exposes retry/discard.")
        let node = ParkedEditsModel.make(
            edits: [], projectNames: [:],
            capabilities: ParkedEditsCapabilities(
                canRetry: true, canDiscard: true, knowsLockState: true),
            now: now)
        #expect(!node.footnote.contains("can't yet tell"))
        #expect(node.actionsNote == nil)
        let retryOnly = ParkedEditsModel.make(
            edits: [], projectNames: [:], capabilities: ParkedEditsCapabilities(canRetry: true),
            now: now)
        #expect(retryOnly.actionsNote != nil)
    }

    // MARK: Disk scanner

    private func makeParkedRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("parked-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func park(
        _ path: String, project: UUID, stampMillis: Int, under store: URL
    ) throws {
        let file = store.appendingPathComponent("convergence/parked", isDirectory: true)
            .appendingPathComponent(project.uuidString, isDirectory: true)
            .appendingPathComponent("\(stampMillis)", isDirectory: true)
            .appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("edit".utf8).write(to: file)
    }

    @Test("the scanner lists one edit per project and path, stamped with the newest copy")
    func scannerReadsAsideCopies() async throws {
        let store = try makeParkedRoot()
        defer { try? FileManager.default.removeItem(at: store) }
        try park("src/app.swift", project: projectA, stampMillis: 1_700_000_100_000, under: store)
        try park("src/app.swift", project: projectA, stampMillis: 1_700_000_500_000, under: store)
        try park("notes.md", project: projectA, stampMillis: 1_700_000_200_000, under: store)
        try park("src/app.swift", project: projectB, stampMillis: 1_700_000_300_000, under: store)

        let scanner = ParkedEditsDiskScanner(durabilityStoreRoot: store)
        #expect(scanner.capabilities == .none)
        let edits = await scanner.parkedEdits()
        #expect(edits.count == 3)
        let app = try #require(edits.first { $0.projectUUID == projectA && $0.path == "src/app.swift" })
        #expect(app.copies == 2)
        #expect(app.since == Date(timeIntervalSince1970: 1_700_000_500))
        #expect(edits.first?.id == app.id, "the newest edit leads")
        #expect(edits.first { $0.path == "notes.md" }?.copies == 1)
    }

    @Test("the scanner skips what does not fit the layout and honours its limit")
    func scannerToleratesStrayFiles() async throws {
        let store = try makeParkedRoot()
        defer { try? FileManager.default.removeItem(at: store) }
        let parked = store.appendingPathComponent("convergence/parked", isDirectory: true)
        try FileManager.default.createDirectory(
            at: parked.appendingPathComponent("not-a-uuid/123", isDirectory: true),
            withIntermediateDirectories: true)
        try Data().write(to: parked.appendingPathComponent("stray.txt"))
        try FileManager.default.createDirectory(
            at: parked.appendingPathComponent("\(projectA.uuidString)/not-a-stamp", isDirectory: true),
            withIntermediateDirectories: true)
        try park("a.txt", project: projectA, stampMillis: 1_700_000_000_000, under: store)
        try park("b.txt", project: projectA, stampMillis: 1_700_000_001_000, under: store)
        try park("c.txt", project: projectA, stampMillis: 1_700_000_002_000, under: store)

        #expect(await ParkedEditsDiskScanner(durabilityStoreRoot: store).parkedEdits().count == 3)
        #expect(await ParkedEditsDiskScanner(durabilityStoreRoot: store, limit: 2).parkedEdits().count == 2)
    }

    // MARK: Node provider

    actor Calls {
        private(set) var retried: [UUID] = []
        private(set) var discarded: [String] = []
        func retry(_ id: UUID) { retried.append(id) }
        func discard(_ id: UUID, _ path: String) { discarded.append("\(id.uuidString)|\(path)") }
    }

    @Test("the node provider knows the lock state, retries by project and discards by path")
    func nodeProviderDelegates() async {
        let calls = Calls()
        let listed = [ParkedEdit(
            projectUUID: projectA, path: "src/a.swift", since: now, holder: "Studio",
            lastAsked: now)]
        let provider = ParkedEditsNodeProvider(
            list: { listed }, retryProject: { await calls.retry($0) },
            discardPath: { await calls.discard($0, $1) })
        #expect(provider.capabilities
            == ParkedEditsCapabilities(canRetry: true, canDiscard: true, knowsLockState: true))
        #expect(await provider.parkedEdits() == listed)
        await provider.retry(listed[0])
        await provider.discard(listed[0])
        #expect(await calls.retried == [projectA])
        #expect(await calls.discarded == ["\(projectA.uuidString)|src/a.swift"])

        let model = ParkedEditsModel.make(
            edits: listed, projectNames: [projectA: "App"], capabilities: provider.capabilities,
            now: now)
        #expect(model.actionsNote == nil)
        #expect(model.groups.first?.rows.first?.lockText == "held by Studio")
        #expect(model.groups.first?.rows.first?.retryText == "asked again just now")
    }

    @Test("a store with nothing parked yet lists nothing")
    func scannerOnAnEmptyStore() async throws {
        let store = try makeParkedRoot()
        defer { try? FileManager.default.removeItem(at: store) }
        #expect(await ParkedEditsDiskScanner(durabilityStoreRoot: store).parkedEdits().isEmpty)
    }
}

/// The redo-ask transcript card's reading of `ResuscitationRedoPrompt` (B7).
@Suite("Redo-ask card prompt")
struct RedoAskCardPromptTests {
    private func prompt(
        reasons: [HydrangeaRedoReason], step: Int = 4, askedAtSeq: UInt64? = 40
    ) -> ResuscitationRedoPrompt {
        ResuscitationRedoPrompt(
            sessionID: SessionID(rawValue: "s1"), title: "Chat", previousOwnerDeviceID: "dev-A",
            step: step, reasons: reasons,
            checkpoint: AgentStepCheckpoint(
                sessionID: SessionID(rawValue: "s1"), backend: .claudeCode,
                turn: .init(turnIndex: 1, nativeTurnID: nil), stepIndex: step - 1,
                native: .init(
                    backendSessionID: "native-1", relativePath: nil, byteLength: nil, sha256: nil,
                    boundary: .claudeDeferMarker(toolUseID: "call_5")),
                pendingToolCall: nil, pendingApprovals: [],
                worktree: .init(path: "/dead/worktree", branch: nil, headCommit: nil,
                                uncommittedDigest: nil),
                resume: .init(model: nil, effort: nil, autoApprove: false, sandbox: nil),
                createdAt: Date(timeIntervalSince1970: 1_700_000_000)),
            nativeTranscriptPath: nil, askedAtSeq: askedAtSeq,
            askedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    @Test("the card names the step and the reasons in one sentence")
    func wording() {
        let one = prompt(reasons: [.networkReach])
        #expect(one.cardTitle == "Step 4 was interrupted")
        #expect(one.cardBody(previousOwner: "Studio")
            == "This chat moved here when Studio stopped in the middle of step 4. It was not "
            + "re-run automatically because it reached the network.")
        #expect(prompt(reasons: [.networkReach, .credentialRead]).reasonText
            == "it reached the network and it read a credential")
        #expect(prompt(reasons: []).reasonText == "the trace can't show what it did")
    }

    @Test("only the question's own note announces the card")
    func announcement() {
        let asked = prompt(reasons: [.traceUnavailable], askedAtSeq: 40)
        let icon = ResuscitationRedoPrompt.noteIcon
        #expect(asked.announces(noteSeq: 40, icon: icon))
        #expect(asked.announces(noteSeq: 38, icon: icon), "events that landed right after the note")
        #expect(!asked.announces(noteSeq: 37, icon: icon))
        #expect(!asked.announces(noteSeq: 41, icon: icon), "a note after the question is not it")
        #expect(!asked.announces(noteSeq: 40, icon: "arrow.clockwise.circle"))
        #expect(!asked.announces(noteSeq: 40, icon: nil))
        #expect(!prompt(reasons: [], askedAtSeq: nil).announces(noteSeq: 40, icon: icon))
    }
}
