import Foundation
import HydrangeaProtocol

@testable import HydrangeaProjectionStore

// Shared fixture builders. Every wire field a derivation reads is spelled out once here so a test
// body says only what it is varying.

enum Fixture {
    static let epoch = Date(timeIntervalSince1970: 1_700_000_000)

    static func at(_ offset: TimeInterval) -> Date { epoch.addingTimeInterval(offset) }

    static func session(
        _ id: String,
        project: String = "proj-a",
        title: String = "session",
        createdAt: TimeInterval? = 0,
        updatedAt: TimeInterval = 0,
        workerParent: String? = nil,
        workerRoot: String? = nil,
        dependencyParent: String? = nil,
        facets: [String: JSONValue]? = nil,
        revertEpoch: UInt64? = nil,
        lastSeq: UInt64 = 0
    ) -> SessionSummary {
        SessionSummary(
            sessionID: SessionID(rawValue: id),
            projectID: project,
            projectName: project,
            backend: .claudeCode,
            status: .idle,
            title: title,
            branch: "main",
            lastSeq: lastSeq,
            revertEpoch: revertEpoch,
            diffStat: nil,
            updatedAt: at(updatedAt),
            workerParentSessionID: workerParent.map { SessionID(rawValue: $0) },
            workerRootSessionID: workerRoot.map { SessionID(rawValue: $0) },
            dependencyParentSessionID: dependencyParent.map { SessionID(rawValue: $0) },
            createdAt: createdAt.map(at),
            appFacets: facets)
    }

    static func project(
        _ id: String,
        name: String = "Project",
        facets: [String: JSONValue]? = nil
    ) -> WireProject {
        WireProject(
            id: ProjectID(rawValue: id),
            name: name,
            defaultBranch: "main",
            sessionCount: 0,
            activeCount: 0,
            rootPath: "/tmp/\(id)",
            appFacets: facets)
    }

    static func dashboard(projects: [WireProject]) -> DashboardSnapshot {
        DashboardSnapshot(counts: .empty, activity: [], projects: projects, todos: [])
    }

    static func approval(
        _ id: String,
        session: String,
        createdAt: TimeInterval = 0,
        toolName: String = "Bash"
    ) -> ApprovalRequest {
        ApprovalRequest(
            id: ApprovalID(rawValue: id),
            sessionID: SessionID(rawValue: session),
            toolCallID: "call-\(id)",
            toolName: toolName,
            input: .object([:]),
            title: "run \(toolName)",
            risk: .execute,
            createdAt: at(createdAt))
    }

    static func event(_ session: String, seq: UInt64, text: String? = nil) -> AgentEvent {
        AgentEvent(
            sessionID: SessionID(rawValue: session),
            seq: seq,
            at: at(TimeInterval(seq)),
            backend: .claudeCode,
            nativeType: nil,
            kind: .assistantText(
                TextChunk(
                    messageID: "m-\(seq)",
                    text: text ?? "line \(seq)",
                    isPartial: false)))
    }

    static func snapshot(
        _ session: String,
        events: [AgentEvent] = [],
        cursor: UInt64 = 0,
        toolSummaries: [ToolSummaryLine] = [],
        approvals: [ApprovalRequest] = [],
        revertEpoch: UInt64? = nil
    ) -> SessionSnapshot {
        SessionSnapshot(
            summary: Fixture.session(session, revertEpoch: revertEpoch),
            recentEvents: events,
            pendingApprovals: approvals,
            cursor: cursor,
            toolSummaries: toolSummaries)
    }

    static func capabilities(unifiedProjection: Bool) -> WireCapabilities {
        WireCapabilities(
            canModifyToolInput: false,
            allowAlwaysScopes: [],
            canServeTreeApprovals: true,
            canServeUnifiedProjection: unifiedProjection)
    }
}
