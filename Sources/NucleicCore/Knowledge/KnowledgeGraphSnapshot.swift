import Foundation

/// The whole-graph read the viewer window draws from, and the single-entity read its inspector
/// shows — the two shapes `search` and `get` cannot produce.
///
/// The MCP tools deliberately never hand an agent the whole graph: `search` caps at
/// `KnowledgeSearchRequest.maxLimit` entities and reports relations only as a *count*, and `get`
/// answers one name at a time. Both are right for an agent spending context on an answer, and both
/// are useless to a canvas, which needs every node and every edge between them at once. So these
/// are separate types on a separate path rather than a widened wire contract — nothing here is
/// serialized to a tool, so growing a field costs nothing.
///
/// They are also where **provenance surfaces**. Every observation and relation has carried
/// `created_by_session` since the first migration, read back only by the store's internal
/// diagnostic seams; ``KnowledgeEntityRecord`` is the first thing that puts it in front of a human.
public struct KnowledgeGraphSnapshot: Sendable, Equatable {
    /// How many entities a snapshot loads unless the caller says otherwise. Well past any graph a
    /// project has grown so far, and low enough that the O(N²) layout stays interactive.
    public static let defaultLimit = 500

    /// One entity, with the counts a node badge needs but not the rows themselves — the inspector
    /// fetches those per selection, so opening a large graph doesn't drag every observation along.
    public struct Node: Sendable, Equatable, Identifiable {
        public let name: String
        public let type: String
        public let createdAt: Date
        public let updatedAt: Date
        public let observationCount: Int
        public let anchorCount: Int
        /// Relations at either end. A self-relation counts once — this is a node's degree on the
        /// canvas, not the two-ended tally `search` reports.
        public let relationCount: Int

        /// Names are unique per graph (case-folded through `KnowledgeStore.nameKey(_:)`), so the
        /// name is the identity all the way up into `ForEach`.
        public var id: String { name }

        public init(
            name: String, type: String, createdAt: Date, updatedAt: Date,
            observationCount: Int, anchorCount: Int, relationCount: Int
        ) {
            self.name = name
            self.type = type
            self.createdAt = createdAt
            self.updatedAt = updatedAt
            self.observationCount = observationCount
            self.anchorCount = anchorCount
            self.relationCount = relationCount
        }
    }

    /// One directed relation. Only edges with *both* endpoints among ``nodes`` appear, so a view
    /// can index into the node table without a nil check.
    public struct Edge: Sendable, Equatable, Identifiable {
        public let from: String
        public let to: String
        public let type: String
        public let createdAt: Date
        public let createdBySession: String?

        /// `(from, to, type)` is the relation table's uniqueness constraint, so it is the id.
        /// Joined on a character no name can contain rather than a separator that could collide.
        public var id: String { "\(from)\u{1}\(to)\u{1}\(type)" }

        public init(
            from: String, to: String, type: String, createdAt: Date, createdBySession: String?
        ) {
            self.from = from
            self.to = to
            self.type = type
            self.createdAt = createdAt
            self.createdBySession = createdBySession
        }
    }

    public let nodes: [Node]
    public let edges: [Edge]
    public let totalEntities: Int
    public let totalRelations: Int
    public let totalObservations: Int

    public init(
        nodes: [Node] = [], edges: [Edge] = [], totalEntities: Int = 0, totalRelations: Int = 0,
        totalObservations: Int = 0
    ) {
        self.nodes = nodes
        self.edges = edges
        self.totalEntities = totalEntities
        self.totalRelations = totalRelations
        self.totalObservations = totalObservations
    }

    /// True when the limit cut entities out of this snapshot. Derived rather than stored: the two
    /// counts are already here, and a stored flag is one more thing that can disagree with them.
    public var isTruncated: Bool { nodes.count < totalEntities }

    /// Entities the limit left out.
    public var hiddenEntityCount: Int { max(0, totalEntities - nodes.count) }

    /// Relations not drawn — either end outside the loaded set, or dropped with it.
    public var hiddenRelationCount: Int { max(0, totalRelations - edges.count) }

    public var isEmpty: Bool { nodes.isEmpty }

    /// The types present, in the order the type filter and the color legend list them: sorted, with
    /// the untyped bucket (`""`, what `add` stores when the agent omitted a type) last because it
    /// is a fallback rather than a name.
    public var types: [String] {
        let distinct = Set(nodes.map(\.type))
        let named = distinct.filter { !$0.isEmpty }.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        return distinct.contains("") ? named + [""] : named
    }
}

/// One entity in full — the inspector's model, and the only read that surfaces
/// `created_by_session`.
///
/// Deliberately not ``KnowledgeEntityDetail``: that type is serialized to the `get` tool, so its
/// `KnowledgeObservationRef` carries exactly the id and text an agent needs and must not grow a
/// field just because a window wants one. This carries timestamps and the writing session on both
/// observations and relations.
public struct KnowledgeEntityRecord: Sendable, Equatable {
    public struct Observation: Sendable, Equatable, Identifiable {
        public let id: Int64
        public let text: String
        public let createdAt: Date
        /// The session that wrote this fact, or nil when it was written outside one — which is what
        /// the viewer's own edits are.
        public let createdBySession: String?

        public init(id: Int64, text: String, createdAt: Date, createdBySession: String?) {
            self.id = id
            self.text = text
            self.createdAt = createdAt
            self.createdBySession = createdBySession
        }
    }

    public struct Relation: Sendable, Equatable, Identifiable {
        public let direction: KnowledgeRelationDirection
        public let type: String
        public let neighborName: String
        public let neighborType: String
        public let createdAt: Date
        public let createdBySession: String?

        /// The relation as the edit vocabulary addresses it — `from` and `to` in graph order, not
        /// in "this entity first" order — so a delete button can hand it straight to
        /// ``KnowledgeEditOperation/deleteRelation(from:to:type:)``.
        public func endpoints(for entity: String) -> (from: String, to: String) {
            switch direction {
            case .outgoing: return (entity, neighborName)
            case .incoming: return (neighborName, entity)
            }
        }

        public var id: String { "\(direction.rawValue)\u{1}\(neighborName)\u{1}\(type)" }

        public init(
            direction: KnowledgeRelationDirection, type: String, neighborName: String,
            neighborType: String, createdAt: Date, createdBySession: String?
        ) {
            self.direction = direction
            self.type = type
            self.neighborName = neighborName
            self.neighborType = neighborType
            self.createdAt = createdAt
            self.createdBySession = createdBySession
        }
    }

    public let name: String
    public let type: String
    public let createdAt: Date
    public let updatedAt: Date
    public let observations: [Observation]
    public let relations: [Relation]
    public let anchors: [KnowledgeAnchor]

    public init(
        name: String, type: String, createdAt: Date, updatedAt: Date,
        observations: [Observation] = [], relations: [Relation] = [],
        anchors: [KnowledgeAnchor] = []
    ) {
        self.name = name
        self.type = type
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.observations = observations
        self.relations = relations
        self.anchors = anchors
    }
}
