import Foundation
import Testing

@testable import NucleicCore

@Suite("MCP container status board") struct MCPContainerStatusBoardTests {
    private static let sessionA = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
    private static let sessionB = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!

    @Test func reportedServerIDIsCarriedThrough() async {
        let board = MCPContainerStatusBoard()
        await board.report(
            sessionID: Self.sessionA, containerName: "box",
            servers: [
                MCPContainerServerReport(
                    name: "docs", serverID: "mcpJSON:docs", state: .starting),
            ])

        let statuses = await board.statuses()

        #expect(statuses.count == 1)
        #expect(statuses.first?.serverID == "mcpJSON:docs")
        #expect(statuses.first?.name == "docs")
        #expect(statuses.first?.placement == .container)
        #expect(statuses.first?.containerName == "box")
        #expect(statuses.first?.attachedSessionIDs == [Self.sessionA])
    }

    /// A reporter that only knew a display name must not produce something a caller could mistake
    /// for a registry id, so the board namespaces it.
    @Test func missingServerIDIsSynthesizedFromTheName() async {
        let board = MCPContainerStatusBoard()
        await board.report(
            sessionID: Self.sessionA, containerName: nil,
            servers: [MCPContainerServerReport(name: "docs", state: .running)])

        #expect(await board.statuses().first?.serverID == "name:docs")
        #expect(
            MCPContainerStatusBoard.serverID(
                for: MCPContainerServerReport(name: "docs", state: .running)) == "name:docs")
        #expect(
            MCPContainerStatusBoard.serverID(
                for: MCPContainerServerReport(
                    name: "docs", serverID: "nucleic:docs", state: .running)) == "nucleic:docs")
    }

    /// Two sessions attaching the same container server share a `serverID` but must not share a
    /// status `id` — the control panel lists one row per session.
    @Test func statusIDStaysUniquePerSessionWhileServerIDIsShared() async {
        let board = MCPContainerStatusBoard()
        let report = MCPContainerServerReport(
            name: "docs", serverID: "nucleic:docs", state: .starting)
        await board.report(sessionID: Self.sessionA, containerName: "box-a", servers: [report])
        await board.report(sessionID: Self.sessionB, containerName: "box-b", servers: [report])

        let statuses = await board.statuses()

        #expect(statuses.count == 2)
        #expect(Set(statuses.map(\.serverID)) == ["nucleic:docs"])
        #expect(Set(statuses.map(\.id)).count == 2)
        #expect(statuses.map(\.id) == [
            "docs#\(Self.sessionA.uuidString)",
            "docs#\(Self.sessionB.uuidString)",
        ])
    }

    @Test func latestReportForASessionAndNameReplacesTheEarlierOne() async {
        let board = MCPContainerStatusBoard()
        await board.report(
            sessionID: Self.sessionA, containerName: "box",
            servers: [
                MCPContainerServerReport(name: "docs", serverID: "nucleic:docs", state: .starting),
            ])
        await board.report(
            sessionID: Self.sessionA, containerName: "box",
            servers: [
                MCPContainerServerReport(
                    name: "docs", serverID: "nucleic:docs", state: .failed,
                    error: "exited early"),
            ])

        let statuses = await board.statuses()

        #expect(statuses.count == 1)
        #expect(statuses.first?.state == .failed)
        #expect(statuses.first?.lastError == "exited early")
    }

    @Test func clearingASessionLeavesOtherSessionsAlone() async {
        let board = MCPContainerStatusBoard()
        await board.report(
            sessionID: Self.sessionA, containerName: "box-a",
            servers: [MCPContainerServerReport(name: "docs", state: .running)])
        await board.report(
            sessionID: Self.sessionB, containerName: "box-b",
            servers: [MCPContainerServerReport(name: "docs", state: .running)])

        await board.clear(sessionID: Self.sessionA)

        let statuses = await board.statuses()
        #expect(statuses.map(\.attachedSessionIDs) == [[Self.sessionB]])
    }

    @Test func statusesAreSortedByNameThenSession() async {
        let board = MCPContainerStatusBoard()
        await board.report(
            sessionID: Self.sessionB, containerName: "box",
            servers: [
                MCPContainerServerReport(name: "zulu", state: .idle),
                MCPContainerServerReport(name: "alpha", state: .idle),
            ])
        await board.report(
            sessionID: Self.sessionA, containerName: "box",
            servers: [MCPContainerServerReport(name: "alpha", state: .idle)])

        let statuses = await board.statuses()

        #expect(statuses.map(\.name) == ["alpha", "alpha", "zulu"])
        #expect(statuses.map(\.attachedSessionIDs.first) == [
            Self.sessionA, Self.sessionB, Self.sessionB,
        ])
    }
}
