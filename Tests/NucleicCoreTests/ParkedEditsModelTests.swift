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

    // MARK: Node provider

    actor Calls {
        private(set) var retried: [UUID] = []
        private(set) var discarded: [String] = []
        func retry(_ id: UUID) { retried.append(id) }
        func discard(_ id: UUID, _ path: String) { discarded.append("\(id.uuidString)|\(path)") }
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

}
