import Foundation
import HydrangeaProjectionStore
import NucleicProjection
import HydrangeaProtocol

enum ProjectionFixture {
    static let epoch = Date(timeIntervalSince1970: 1_700_000_000)

    static func date(_ offset: TimeInterval) -> Date { epoch.addingTimeInterval(offset) }

    static var readyPeerFacets: [String: JSONValue] {
        NucleicFacetCodec.setting(
            NucleicPeerFacet(), namespace: NucleicFacetNamespace.projection)
    }

    static func capabilities(_ ready: Bool = true) -> WireCapabilities {
        WireCapabilities(
            canModifyToolInput: false,
            allowAlwaysScopes: [],
            canServeTreeApprovals: true,
            canServeUnifiedProjection: ready)
    }

    static func session(
        _ id: String,
        project: String = "project",
        title: String? = nil,
        status: SessionStatus = .idle,
        disposition: TurnDisposition? = nil,
        createdAt: TimeInterval = 0,
        updatedAt: TimeInterval? = nil,
        lastUserMessageAt: TimeInterval? = nil,
        favorite: Bool = false,
        archived: Bool = false,
        pendingApprovals: Int = 0,
        pendingQuestions: Int? = nil,
        workerParent: String? = nil,
        workerRoot: String? = nil,
        branch: String = "feature",
        parentRef: String? = "main",
        shipBranch: String? = nil,
        facet: NucleicSessionFacet? = NucleicSessionFacet(orchestra: false),
        rawFacets: [String: JSONValue]? = nil
    ) -> SessionSummary {
        let facets = rawFacets ?? facet.map {
            NucleicFacetCodec.setting($0, namespace: NucleicFacetNamespace.session)
        }
        return SessionSummary(
            sessionID: SessionID(rawValue: id),
            projectID: project,
            projectName: project,
            backend: .codex,
            status: status,
            disposition: disposition,
            title: title ?? id,
            branch: branch,
            lastSeq: 0,
            diffStat: nil,
            pendingApprovalCount: pendingApprovals,
            pendingQuestionCount: pendingQuestions,
            favorite: favorite,
            archived: archived,
            effort: "high",
            auto: false,
            shipBranch: shipBranch,
            updatedAt: date(updatedAt ?? createdAt),
            lastUserMessageAt: lastUserMessageAt.map(date),
            workerParentSessionID: workerParent.map(SessionID.init(rawValue:)),
            workerRootSessionID: workerRoot.map(SessionID.init(rawValue:)),
            worktreePath: "/tmp/\(id)",
            createdAt: date(createdAt),
            parentRef: parentRef,
            appFacets: facets)
    }

    static func project(
        _ id: String = "project",
        facet: NucleicProjectFacet? = NucleicProjectFacet(
            isNucleicControlled: true, nvrsionActive: false),
        rawFacets: [String: JSONValue]? = nil
    ) -> WireProject {
        let facets = rawFacets ?? facet.map {
            NucleicFacetCodec.setting($0, namespace: NucleicFacetNamespace.project)
        }
        return WireProject(
            id: ProjectID(rawValue: id), name: id, defaultBranch: "main",
            sessionCount: 0, activeCount: 0, branches: ["main", "staging"],
            rootPath: "/tmp/\(id)", appFacets: facets)
    }

    static func approval(
        _ id: String,
        session: String,
        at offset: TimeInterval = 0,
        questions: Int? = nil
    ) -> ApprovalRequest {
        let input: JSONValue
        let toolName: String
        if let questions {
            toolName = AskUserQuestion.toolName
            input = .object([
                "questions": .array((0..<questions).map { index in
                    .object([
                        "question": .string("Question \(index)"),
                        "multiSelect": .bool(false),
                        "options": .array([]),
                    ])
                })
            ])
        } else {
            toolName = "Bash"
            input = .object([:])
        }
        return ApprovalRequest(
            id: ApprovalID(rawValue: id), sessionID: SessionID(rawValue: session),
            toolCallID: "call-\(id)", toolName: toolName, input: input,
            title: id, risk: .execute, createdAt: date(offset))
    }

    static func host(
        _ id: String = "host",
        label: String = "Mac",
        sessions: [SessionSummary],
        projects: [WireProject]? = nil,
        approvals: [SessionID: [ApprovalRequest]] = [:],
        capabilities: WireCapabilities? = capabilities(),
        peerFacets: [String: JSONValue]? = readyPeerFacets,
        revision: UInt64 = 1
    ) -> HydrangeaHostProjection {
        let ordered = sessions.sorted {
            let left = $0.createdAt ?? $0.updatedAt
            let right = $1.createdAt ?? $1.updatedAt
            if left != right { return left < right }
            return $0.sessionID.rawValue < $1.sessionID.rawValue
        }
        let ids = Set(ordered.map(\.sessionID))
        var parents: [SessionID: SessionID] = [:]
        var children: [SessionID: [SessionID]] = [:]
        for session in ordered {
            if let parent = session.workerParentSessionID, ids.contains(parent),
                parent != session.sessionID
            {
                parents[session.sessionID] = parent
                children[parent, default: []].append(session.sessionID)
            }
        }
        var roots: [SessionID: SessionID] = [:]
        for session in ordered {
            var cursor = session.sessionID
            var seen: Set<SessionID> = [cursor]
            while let parent = parents[cursor], seen.insert(parent).inserted { cursor = parent }
            roots[session.sessionID] = cursor == session.sessionID
                ? (session.workerRootSessionID ?? cursor) : cursor
        }
        var pools: [ProjectID: [SessionSummary]] = [:]
        for session in ordered {
            pools[ProjectID(rawValue: session.projectID), default: []].append(session)
        }
        return HydrangeaHostProjection(
            id: id,
            hostLabel: label,
            capabilities: capabilities,
            projects: projects ?? [project()],
            sessions: ordered,
            dashboard: nil,
            approvalsBySubscription: approvals,
            peerFacets: peerFacets,
            connectivity: .connected(transport: .lan),
            availability: capabilities?.canServeUnifiedProjection == true
                ? .ready : .requiresUpdate(hostLabel: label),
            revision: revision,
            tree: HydrangeaProjectionTree(
                parentBySession: parents, childrenBySession: children, rootBySession: roots),
            dependencyTree: .empty,
            sessionsByProject: pools)
    }

    static func snapshot(_ hosts: [HydrangeaHostProjection], revision: UInt64 = 1)
        -> HydrangeaProjectionSnapshot
    {
        HydrangeaProjectionSnapshot(revision: revision, hosts: hosts)
    }

    static func event(_ session: String, seq: UInt64) -> AgentEvent {
        AgentEvent(
            sessionID: SessionID(rawValue: session), seq: seq,
            at: date(TimeInterval(seq)), backend: .codex, nativeType: nil,
            kind: .assistantText(
                TextChunk(messageID: "m-\(seq)", text: "line \(seq)", isPartial: false)))
    }
}
