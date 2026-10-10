import Foundation
import HydrangeaProtocol

public struct NucleicProjectProjection: Identifiable, Sendable, Equatable {
    public let id: NucleicProjectionProjectKey
    public var key: NucleicProjectionProjectKey { id }
    public let projectID: ProjectID
    public let name: String
    public let rootPath: String?
    public let defaultBranch: String
    public let branches: [String]
    public let shipBase: String
    public let isNucleicControlled: Bool?
    public let nvrsionActive: Bool?
    public let nvrsionTrunk: NucleicNvrsionTrunkFacet?
    public let knowledgeGraphAvailable: Bool?
    public let buildAvailable: Bool?
    public let runAvailable: Bool?
    public let sandboxed: Bool
    public let sessionCount: Int
    public let activeCount: Int
    public let hostID: String
    public let hostLabel: String
    public let isRemote: Bool
    public let sessionPool: [NucleicSessionRow]
    public let mainSessions: [NucleicSessionRow]
    public let workers: [NucleicSessionRow]
    public let facet: NucleicProjectFacet?

    /// Mirrors `Session.shipBaseBranch`: session override, project override, source ref, default.
    /// The reserved push destination is skipped because a comparison/PR base must be a branch.
    public func shipBase(for session: NucleicSessionRow) -> String {
        if let branch = Self.usableShipBranch(session.shipBranch) { return branch }
        if let branch = Self.usableShipBranch(facet?.autoShipBranch) { return branch }
        return session.parentRef ?? defaultBranch
    }

    public init(
        project: WireProject,
        hostID: String,
        hostLabel: String,
        localHostID: String,
        sessionPool: [NucleicSessionRow]
    ) {
        self.init(
            project: project, facet: project.nucleicFacet(legacyFallback: true),
            hostID: hostID, hostLabel: hostLabel,
            localHostID: localHostID, sessionPool: sessionPool)
    }

    init(
        project: WireProject,
        facet: NucleicProjectFacet?,
        hostID: String,
        hostLabel: String,
        localHostID: String,
        sessionPool: [NucleicSessionRow]
    ) {
        let ordered = sessionPool.sorted(by: Self.sidebarOrder)
        id = NucleicProjectionProjectKey(hostID: hostID, projectID: project.id)
        projectID = project.id
        name = project.name
        rootPath = project.rootPath
        defaultBranch = project.defaultBranch
        branches = project.branches
        shipBase = Self.usableShipBranch(facet?.autoShipBranch) ?? project.defaultBranch
        isNucleicControlled = facet?.isNucleicControlled
        nvrsionActive = facet?.nvrsionActive
        nvrsionTrunk = facet?.nvrsionTrunk
        knowledgeGraphAvailable = facet?.knowledgeGraphAvailable
        buildAvailable = facet?.buildRun?.buildAvailable
        runAvailable = facet?.buildRun?.runAvailable
        sandboxed = project.sandboxed
        sessionCount = project.sessionCount
        activeCount = project.activeCount
        self.hostID = hostID
        self.hostLabel = hostLabel
        isRemote = hostID != localHostID
        self.sessionPool = ordered
        mainSessions = ordered.filter { !$0.archived && !$0.isWorker }
        workers = ordered.filter(\.isWorker)
        self.facet = facet
    }

    /// Favorites first, then the last user message (or creation) newest-first.
    public static func sidebarOrder(_ lhs: NucleicSessionRow, _ rhs: NucleicSessionRow) -> Bool {
        if lhs.favorite != rhs.favorite { return lhs.favorite && !rhs.favorite }
        let left = lhs.lastUserMessageAt ?? lhs.createdAt
        let right = rhs.lastUserMessageAt ?? rhs.createdAt
        if left != right { return left > right }
        return lhs.id.sessionID.rawValue < rhs.id.sessionID.rawValue
    }

    private static func usableShipBranch(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
            !value.isEmpty, value != "nucleic:push"
        else { return nil }
        return value
    }
}
