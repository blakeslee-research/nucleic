import Foundation
import HydrangeaProtocol

// The shared contract for the per-project **knowledge graph** — the store behind the four
// agent-facing MCP tools `nucleic_knowledge_search`, `nucleic_knowledge_get`,
// `nucleic_knowledge_add`, and `nucleic_knowledge_edit`.
//
// The model is deliberately small, and every part of it is addressed by *name* from the agent's
// side (ids are an implementation detail the store hands back so observations can be edited):
//
// - **Entity** — a named, typed node ("MergeQueue", type `component`). Names are the agent's
//   handle on the graph; the store treats them as unique per project, case- and
//   composition-insensitively — `MergeQueue`, `mergequeue`, `Café` and `CAFÉ` each name one
//   entity, and the casing the caller first used is what it is displayed with.
// - **Observation** — one atomic text fact attached to an entity, stamped with the session that
//   added it. Atomic so a later edit can retract exactly one claim.
// - **Relation** — a typed directed edge between two entities ("MergeQueue" —`serializes`→
//   "WorktreeMerge").
// - **Anchor** — a repo-relative file path (plus optional detail) tying an entity to code, so a
//   search by path can answer "what do we already know about this file?".
//
// This file is types only: no storage, no I/O, no policy. The storage actor and the MCP server
// plumbing are built against it separately. Every reply serializes through ``JSONValue`` and
// ``JSONValue/canonicalString()`` so key order is deterministic and the server tests can pin the
// exact strings documented above each reply.

// MARK: - Wire formatting helpers

/// Serialization details shared by every knowledge reply. Dates cross the wire as ISO-8601
/// internet date-time strings (no fractional seconds — the graph's resolution is "when did we
/// learn this", not milliseconds), and every payload is emitted through
/// ``JSONValue/canonicalString()`` so keys are sorted and the bytes are reproducible.
public enum KnowledgeWire {
    /// Built once and never mutated. Formatter construction is expensive enough to have shown up
    /// in hang reports elsewhere in the codebase (see `StatusFeed`), and `ISO8601DateFormatter` is
    /// documented thread-safe once configured — `nonisolated(unsafe)` only silences the
    /// conservative Sendable check.
    private nonisolated(unsafe) static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// The canonical wire rendering of a timestamp, e.g. `2026-08-07T14:03:11Z`.
    public static func timestamp(_ date: Date) -> String { iso.string(from: date) }

    /// Parse a wire timestamp back into a `Date` (round-trips ``timestamp(_:)``).
    public static func date(_ string: String) -> Date? { iso.date(from: string) }

    /// `.string(timestamp)` — the JSON form of a timestamp.
    public static func timestampValue(_ date: Date) -> JSONValue { .string(timestamp(date)) }

    /// Integers ride the wire as JSON numbers; `JSONValue` already renders whole doubles without a
    /// decimal point, so this is just the conversion in one place.
    public static func count(_ value: Int) -> JSONValue { .number(Double(value)) }

    /// `nil` becomes JSON `null` rather than an omitted key, so optional fields keep a stable shape.
    public static func optionalString(_ value: String?) -> JSONValue {
        value.map(JSONValue.string) ?? .null
    }

    /// `{"denied": true, "message": …}` — the shape every knowledge reply uses when the call was
    /// refused (feature off, project unavailable, out of scope).
    public static func denied(_ message: String) -> String {
        JSONValue.object([
            "denied": .bool(true), "message": .string(message),
        ]).canonicalString()
    }

    /// `{"failed": true, "message": …}` — the shape every knowledge reply uses when the call was
    /// allowed but the store could not complete it.
    public static func failed(_ message: String) -> String {
        JSONValue.object([
            "failed": .bool(true), "message": .string(message),
        ]).canonicalString()
    }
}

// MARK: - Domain values

/// The starter vocabulary for entity types. Types remain free-form strings — a project may still
/// introduce `runbook`, `service`, or any classifier that fits it — but these names carry shared
/// semantics across the agent tools, the viewer, and the documentation.
public enum KnowledgeEntityTypeVocabulary {
    /// A living, cross-session record for a feature: what it is for, its durable design and plan,
    /// implementation milestones, current progress, and remaining or blocked work. Those facets
    /// stay as separate atomic observations so each can be corrected without rewriting the rest.
    public static let feature = "feature"

    /// Offered by the viewer before a project has used any types of its own. `feature` leads because
    /// it is the type whose value depends most on being established before implementation begins.
    public static let suggested = [
        feature, "component", "decision", "convention", "gotcha", "reference", "person",
    ]
}

/// A named, typed node of the graph. `name` is the agent's handle (unique per project, compared
/// with case folded and Unicode composition normalized — one entity answers to `Café`, `café` and
/// `CAFÉ`, and keeps the spelling it was created with); `type` is a free-form lowercase classifier
/// the agent chooses (`feature`, `component`, `decision`, `person`, `convention`, …) rather than a
/// closed enum, so the vocabulary can grow with the project.
public struct KnowledgeEntity: Sendable, Equatable {
    public let id: Int64
    public let name: String
    public let type: String
    public let createdAt: Date
    /// Bumped whenever an observation, relation, or anchor of this entity changes — this is what
    /// "recently updated" in the digest and the default search ordering key off.
    public let updatedAt: Date

    public init(id: Int64, name: String, type: String, createdAt: Date, updatedAt: Date) {
        self.id = id
        self.name = name
        self.type = type
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// One atomic fact about an entity. Atomicity is the point: an observation is a single claim, so a
/// later `updateObservation`/`deleteObservation` can retract exactly the thing that went stale.
public struct KnowledgeObservation: Sendable, Equatable {
    public let id: Int64
    public let entityID: Int64
    public let text: String
    /// The session that recorded it, for provenance. `nil` for rows written outside a session
    /// (import, migration, seeding).
    public let createdBySession: String?
    public let createdAt: Date

    public init(
        id: Int64, entityID: Int64, text: String, createdBySession: String?, createdAt: Date
    ) {
        self.id = id
        self.entityID = entityID
        self.text = text
        self.createdBySession = createdBySession
        self.createdAt = createdAt
    }
}

/// A typed directed edge. Direction is meaningful and the `type` reads as the verb from `from` to
/// `to` ("A" —`depends_on`→ "B"). `(fromEntityID, toEntityID, type)` is the store's uniqueness key.
public struct KnowledgeRelation: Sendable, Equatable {
    public let id: Int64
    public let fromEntityID: Int64
    public let toEntityID: Int64
    public let type: String
    public let createdBySession: String?
    public let createdAt: Date

    public init(
        id: Int64, fromEntityID: Int64, toEntityID: Int64, type: String,
        createdBySession: String?, createdAt: Date
    ) {
        self.id = id
        self.fromEntityID = fromEntityID
        self.toEntityID = toEntityID
        self.type = type
        self.createdBySession = createdBySession
        self.createdAt = createdAt
    }
}

/// A file-path tie from an entity to code. `path` is repo-relative; `detail` is an optional short
/// note about *what* in that file matters (a symbol name, a section). `(entityID, path)` is the
/// store's uniqueness key.
public struct KnowledgeAnchor: Sendable, Equatable {
    public let id: Int64
    public let entityID: Int64
    public let path: String
    public let detail: String?
    public let createdAt: Date

    public init(id: Int64, entityID: Int64, path: String, detail: String?, createdAt: Date) {
        self.id = id
        self.entityID = entityID
        self.path = path
        self.detail = detail
        self.createdAt = createdAt
    }

    public func jsonValue() -> JSONValue {
        .object([
            "path": .string(path),
            "detail": KnowledgeWire.optionalString(detail),
        ])
    }
}

// MARK: - Requests

/// A `nucleic_knowledge_search` call. An empty or absent `query` selects **overview mode**: the
/// store answers with the graph's digest and a type index instead of matches, which is what a
/// session uses to orient itself before it knows what to ask for.
public struct KnowledgeSearchRequest: Sendable, Equatable {
    /// Free text matched against entity names, types, and observation text: a match is
    /// case-insensitive substring containment of any whitespace-separated token, and nothing
    /// looser — a query for `cafe` does not find `café`, whatever full-text index happens to be
    /// underneath. `nil`/empty ⇒ overview mode.
    public let query: String?
    /// Restrict to entities of this type.
    public let entityType: String?
    /// Restrict to entities anchored at (or under) this repo-relative path.
    public let path: String?
    /// Maximum matches to return, clamped to ``limitRange`` by ``init``.
    public let limit: Int

    /// The default page size — enough to be useful in one tool result without flooding context.
    public static let defaultLimit = 20
    /// The hard cap; a larger request is clamped rather than refused.
    public static let maxLimit = 100
    public static let limitRange = 1...maxLimit

    public init(
        query: String? = nil, entityType: String? = nil, path: String? = nil,
        limit: Int = KnowledgeSearchRequest.defaultLimit
    ) {
        self.query = query
        self.entityType = entityType
        self.path = path
        self.limit = min(max(limit, KnowledgeSearchRequest.limitRange.lowerBound),
                         KnowledgeSearchRequest.limitRange.upperBound)
    }

    /// Whether this call asks for the graph overview rather than matches.
    public var isOverview: Bool {
        (query?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }
}

/// A `nucleic_knowledge_get` call: fetch entities in full, by name.
public struct KnowledgeGetRequest: Sendable, Equatable {
    public let names: [String]

    public init(names: [String]) {
        self.names = names
    }
}

/// One entity to create or extend. Adds are **upserts and additive**: an existing entity keeps its
/// observations and gains the new ones, and `type` is applied only when the entity is created (use
/// `setEntityType` to change an existing one) so a careless add cannot reclassify the graph.
public struct KnowledgeEntityUpsert: Sendable, Equatable {
    public let name: String
    /// The type to give a newly created entity. `nil` ⇒ the store's fallback type.
    public let type: String?
    public let observations: [String]
    public let anchors: [KnowledgeAnchorUpsert]

    public init(
        name: String, type: String? = nil, observations: [String] = [],
        anchors: [KnowledgeAnchorUpsert] = []
    ) {
        self.name = name
        self.type = type
        self.observations = observations
        self.anchors = anchors
    }
}

/// A file anchor to attach during an add. Re-adding the same `(entity, path)` is a no-op.
public struct KnowledgeAnchorUpsert: Sendable, Equatable {
    public let path: String
    public let detail: String?

    public init(path: String, detail: String? = nil) {
        self.path = path
        self.detail = detail
    }
}

/// A relation to create, addressed by entity **name**. Either endpoint that does not exist yet is
/// auto-created (reported back in ``KnowledgeAddResult/autoCreatedEntities``) so the agent can
/// record an edge without a separate round trip for its endpoints.
public struct KnowledgeRelationUpsert: Sendable, Equatable {
    public let from: String
    public let to: String
    public let type: String

    public init(from: String, to: String, type: String) {
        self.from = from
        self.to = to
        self.type = type
    }
}

/// A `nucleic_knowledge_add` call. Entities are applied before relations, so a relation may name an
/// entity created earlier in the same call.
public struct KnowledgeAddRequest: Sendable, Equatable {
    public let entities: [KnowledgeEntityUpsert]
    public let relations: [KnowledgeRelationUpsert]

    public init(entities: [KnowledgeEntityUpsert] = [], relations: [KnowledgeRelationUpsert] = []) {
        self.entities = entities
        self.relations = relations
    }
}

/// One mutation of the graph. Everything an agent can *change or retract* lives here; everything it
/// can *append* lives in ``KnowledgeAddRequest``. Entities are addressed by name, observations by
/// the id the store handed back from a search or get.
public enum KnowledgeEditOperation: Sendable, Equatable {
    /// Rename an entity, keeping its observations, relations, and anchors. Fails if `newName` is
    /// already taken — by the same folded comparison that makes names unique, so `CAFÉ` collides
    /// with an existing `Café`. Re-spelling an entity's own name (`mergequeue` → `MergeQueue`) is
    /// not a collision.
    case renameEntity(name: String, newName: String)
    /// Reclassify an entity.
    case setEntityType(name: String, type: String)
    /// Fold `source` into `into` and delete it: one thing that got recorded under two names becomes
    /// one entity again.
    ///
    /// The survivor keeps its own name, type and creation date; everything hanging off `source`
    /// moves to it **with its provenance intact** — an observation keeps its id, its text and the
    /// session that first wrote it, so a merge launders nothing. Exact-duplicate observations, an
    /// anchor path the survivor already carries, and a relation it already has are dropped rather
    /// than duplicated, as are the edges that ran *between* the two entities (they were the "these
    /// are related" links that the merge just made vacuous). An untyped survivor adopts the
    /// source's type; a typed one keeps its own.
    ///
    /// This is the operation to reach for when `rename_entity` would collide — renaming
    /// `MergeQueue` onto an existing `Merge queue` is refused precisely because it would silently
    /// have to discard one of them.
    case mergeEntities(source: String, into: String)
    /// Delete an entity **and everything hanging off it** — its observations, its anchors, and every
    /// relation with it at either end. The entities on the far end of those relations survive and
    /// count as updated: losing an edge changes what is known about them, so their `updated_at`
    /// moves and the digest's recency reflects it.
    case deleteEntity(name: String)
    /// Replace one observation's text in place, keeping its id and provenance.
    case updateObservation(id: Int64, text: String)
    /// Retract one observation.
    case deleteObservation(id: Int64)
    /// Remove one directed, typed edge. All three parts must match.
    case deleteRelation(from: String, to: String, type: String)
    /// Attach a file anchor to an existing entity.
    case addAnchor(entity: String, path: String, detail: String?)
    /// Detach a file anchor from an entity.
    case removeAnchor(entity: String, path: String)
}

/// A `nucleic_knowledge_edit` call. Operations are applied **in order**, and each is reported
/// independently in ``KnowledgeEditResult/outcomes`` — a failing operation does not abandon the
/// ones after it, because a batch of unrelated corrections should not be lost to one stale id.
public struct KnowledgeEditRequest: Sendable, Equatable {
    public let operations: [KnowledgeEditOperation]

    public init(operations: [KnowledgeEditOperation]) {
        self.operations = operations
    }
}

// MARK: - Shared result parts

/// An observation reduced to what a reply carries: the id needed to edit it, and its text.
public struct KnowledgeObservationRef: Sendable, Equatable {
    public let id: Int64
    public let text: String

    public init(id: Int64, text: String) {
        self.id = id
        self.text = text
    }

    public func jsonValue() -> JSONValue {
        .object(["id": .number(Double(id)), "text": .string(text)])
    }
}

/// Which way a relation points relative to the entity being reported.
public enum KnowledgeRelationDirection: String, Sendable, Equatable {
    /// This entity is the relation's `from` end.
    case outgoing
    /// This entity is the relation's `to` end.
    case incoming
}

/// One edge as seen from an entity: the neighbor's name and type, the relation type, and which way
/// it points. This is the shape `get` uses so the agent can walk the graph by name.
public struct KnowledgeRelationRef: Sendable, Equatable {
    public let direction: KnowledgeRelationDirection
    public let type: String
    public let neighborName: String
    public let neighborType: String

    public init(
        direction: KnowledgeRelationDirection, type: String, neighborName: String,
        neighborType: String
    ) {
        self.direction = direction
        self.type = type
        self.neighborName = neighborName
        self.neighborType = neighborType
    }

    public func jsonValue() -> JSONValue {
        .object([
            "direction": .string(direction.rawValue),
            "type": .string(type),
            "neighbor": .string(neighborName),
            "neighbor_type": .string(neighborType),
        ])
    }
}

/// How many entities carry a given type. Modeled as a struct rather than a tuple so it stays
/// `Equatable`/`Hashable` and can be named in other types' signatures.
public struct KnowledgeTypeCount: Sendable, Equatable, Hashable {
    public let type: String
    public let count: Int

    public init(type: String, count: Int) {
        self.type = type
        self.count = count
    }

    public func jsonValue() -> JSONValue {
        .object(["type": .string(type), "count": KnowledgeWire.count(count)])
    }
}

/// The entity names filed under one type — the overview mode's index, so a session can see the
/// shape of the graph without fetching every entity.
public struct KnowledgeTypeIndexEntry: Sendable, Equatable {
    public let type: String
    public let names: [String]

    public init(type: String, names: [String]) {
        self.type = type
        self.names = names
    }

    public func jsonValue() -> JSONValue {
        .object(["type": .string(type), "names": .array(names.map(JSONValue.string))])
    }
}

/// An entity in the digest's "recently updated" list.
public struct KnowledgeRecentEntity: Sendable, Equatable {
    public let name: String
    public let type: String
    public let updatedAt: Date

    public init(name: String, type: String, updatedAt: Date) {
        self.name = name
        self.type = type
        self.updatedAt = updatedAt
    }

    public func jsonValue() -> JSONValue {
        .object([
            "name": .string(name),
            "type": .string(type),
            "updated_at": KnowledgeWire.timestampValue(updatedAt),
        ])
    }
}

// MARK: - Digest

/// A whole-graph summary: totals, the type histogram, and what changed most recently. Two consumers
/// share it — the session **environment briefing** (via ``renderBriefing()``, plain text) and
/// `nucleic_knowledge_search`'s overview mode (via ``jsonValue()``).
///
/// An empty graph is a first-class case, not an omission: ``renderBriefing()`` still emits a line
/// saying the graph exists and should be seeded, because a session that is never told the store is
/// there will never write to it.
public struct KnowledgeDigest: Sendable, Equatable {
    public let entityCount: Int
    public let relationCount: Int
    public let observationCount: Int
    /// Descending by count, capped by the producer.
    public let typeCounts: [KnowledgeTypeCount]
    /// Most-recently-updated first, capped by the producer.
    public let recentlyUpdated: [KnowledgeRecentEntity]

    /// How many types the briefing lists before summarizing the rest as "+N more".
    public static let briefingTypeLimit = 6
    /// How many recently-updated entities the briefing lists.
    public static let briefingRecentLimit = 5
    /// A session prompt should carry enough of the graph's vocabulary for an agent to reuse names
    /// and make relations deliberately, without turning a large graph into an unbounded prompt.
    public static let briefingEntityNameLimit = 80

    public init(
        entityCount: Int, relationCount: Int, observationCount: Int,
        typeCounts: [KnowledgeTypeCount] = [], recentlyUpdated: [KnowledgeRecentEntity] = []
    ) {
        self.entityCount = entityCount
        self.relationCount = relationCount
        self.observationCount = observationCount
        self.typeCounts = typeCounts
        self.recentlyUpdated = recentlyUpdated
    }

    /// A digest for a project whose graph has never been written to.
    public static let empty = KnowledgeDigest(
        entityCount: 0, relationCount: 0, observationCount: 0)

    public var isEmpty: Bool { entityCount == 0 }

    /// A compact plain-text block for the session environment briefing. Multi-line, no markdown
    /// headings, no trailing newline — the caller composes it into a larger briefing.
    public func renderBriefing(
        typeIndex: [KnowledgeTypeIndexEntry] = [], unlinkedEntityCount: Int = 0,
        unlinkedEntities: [String] = []
    ) -> String {
        guard !isEmpty else {
            return """
                This project has a knowledge graph (`nucleic_knowledge_search` / `_get` / `_add` / \
                `_edit`) and it is currently empty. Seed it as you learn the project: record \
                features, components, decisions, and conventions as named entities with atomic \
                observations, anchor them to the files they describe, and link them with typed \
                relations, so the next session starts where you left off. A `feature` is the living \
                cross-session record of its description, durable plan, implementation progress, \
                and remaining work; update superseded observations instead of appending a journal.
                """
        }
        var lines: [String] = [
            "Project knowledge graph: \(entityCount) \(Self.plural(entityCount, "entity", "entities")), "
                + "\(observationCount) \(Self.plural(observationCount, "observation", "observations")), "
                + "\(relationCount) \(Self.plural(relationCount, "relation", "relations")). "
                + "Before creating or renaming an entity, inspect the known names below and use "
                + "`nucleic_knowledge_search` / `_get` to find the related existing concepts. "
                + "Except for the graph's first entity or a genuinely independent concept, add "
                + "at least one typed relation in the same `nucleic_knowledge_add` call. Use a "
                + "`feature` entity as the living cross-session record for a feature's description, "
                + "durable plan, implementation progress, and remaining work; update superseded "
                + "observations instead of appending a journal."
        ]
        if !typeCounts.isEmpty {
            let shown = typeCounts.prefix(Self.briefingTypeLimit)
            var summary = shown.map { "\($0.type) (\($0.count))" }.joined(separator: ", ")
            let hidden = typeCounts.count - shown.count
            if hidden > 0 { summary += ", +\(hidden) more" }
            lines.append("  types: \(summary)")
        }
        if !recentlyUpdated.isEmpty {
            lines.append("  recently updated:")
            for entity in recentlyUpdated.prefix(Self.briefingRecentLimit) {
                lines.append("    - \(entity.name) [\(entity.type)]")
            }
        }
        if !typeIndex.isEmpty {
            lines.append("  known entities by type (reuse these exact names when linking):")
            var remaining = Self.briefingEntityNameLimit
            var shown = 0
            for entry in typeIndex where remaining > 0 {
                let names = Array(entry.names.prefix(remaining))
                guard !names.isEmpty else { continue }
                let label = entry.type.isEmpty ? "untyped" : entry.type
                lines.append("    \(label): \(names.joined(separator: ", "))")
                shown += names.count
                remaining -= names.count
            }
            if shown < entityCount {
                lines.append(
                    "    (showing \(shown) of \(entityCount); call "
                        + "`nucleic_knowledge_search` with no query for the full index)")
            }
        }
        if unlinkedEntityCount > 0 {
            let names = unlinkedEntities.joined(separator: ", ")
            var line = "  unlinked entities needing relation review (\(unlinkedEntityCount))"
            if !names.isEmpty { line += ": \(names)" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    /// The digest's wire form, embedded by ``KnowledgeSearchReply`` in overview mode:
    /// ```json
    /// {"entity_count":3,"observation_count":9,"relation_count":2,
    ///  "type_counts":[{"count":2,"type":"component"}],
    ///  "recently_updated":[{"name":"MergeQueue","type":"component","updated_at":"2026-08-07T14:03:11Z"}]}
    /// ```
    public func jsonValue() -> JSONValue {
        .object([
            "entity_count": KnowledgeWire.count(entityCount),
            "observation_count": KnowledgeWire.count(observationCount),
            "relation_count": KnowledgeWire.count(relationCount),
            "type_counts": .array(typeCounts.map { $0.jsonValue() }),
            "recently_updated": .array(recentlyUpdated.map { $0.jsonValue() }),
        ])
    }

    /// Standalone serialization, for callers that want the digest on its own wire.
    public func wireJSON() -> String { jsonValue().canonicalString() }

    private static func plural(_ count: Int, _ one: String, _ many: String) -> String {
        count == 1 ? one : many
    }
}

// MARK: - Search

/// One entity matched by a search, summarized: enough to decide whether to `get` it in full, and
/// not so much that a page of matches buries the session in text. `observations` is capped at
/// ``observationLimit`` and leads with the ones that matched the query.
public struct KnowledgeSearchMatch: Sendable, Equatable {
    public let name: String
    public let type: String
    public let updatedAt: Date
    /// The matching (or, absent a query, the leading) observations — capped.
    public let observations: [KnowledgeObservationRef]
    /// Total observations on the entity, so a truncated list is visibly truncated.
    public let observationCount: Int
    /// Edges at either end, counted rather than listed — `get` is where edges are enumerated.
    public let relationCount: Int
    public let anchors: [KnowledgeAnchor]

    /// How many observations a match carries.
    public static let observationLimit = 5

    public init(
        name: String, type: String, updatedAt: Date,
        observations: [KnowledgeObservationRef] = [], observationCount: Int = 0,
        relationCount: Int = 0, anchors: [KnowledgeAnchor] = []
    ) {
        self.name = name
        self.type = type
        self.updatedAt = updatedAt
        self.observations = observations
        self.observationCount = observationCount
        self.relationCount = relationCount
        self.anchors = anchors
    }

    public func jsonValue() -> JSONValue {
        .object([
            "name": .string(name),
            "type": .string(type),
            "updated_at": KnowledgeWire.timestampValue(updatedAt),
            "observations": .array(observations.map { $0.jsonValue() }),
            "observation_count": KnowledgeWire.count(observationCount),
            "relation_count": KnowledgeWire.count(relationCount),
            "anchors": .array(anchors.map { $0.jsonValue() }),
        ])
    }
}

/// The payload of a successful search. In query mode `matches` is populated and `overview`/
/// `typeIndex` are `nil`; in overview mode (`query` empty) `overview` and `typeIndex` are populated
/// and `matches` is empty.
public struct KnowledgeSearchResult: Sendable, Equatable {
    public let matches: [KnowledgeSearchMatch]
    /// Entities in the whole graph (not the page) — so a truncated page is visibly a page.
    public let totalEntityCount: Int
    /// Overview mode only.
    public let overview: KnowledgeDigest?
    /// Overview mode only; capped by the producer.
    public let typeIndex: [KnowledgeTypeIndexEntry]?

    public init(
        matches: [KnowledgeSearchMatch] = [], totalEntityCount: Int = 0,
        overview: KnowledgeDigest? = nil, typeIndex: [KnowledgeTypeIndexEntry]? = nil
    ) {
        self.matches = matches
        self.totalEntityCount = totalEntityCount
        self.overview = overview
        self.typeIndex = typeIndex
    }
}

/// The result of `nucleic_knowledge_search`.
///
/// **Wire shape — `.result`** (keys sorted by `canonicalString()`; `overview` and `type_index` are
/// present only in overview mode):
/// ```json
/// {"ok":true,
///  "match_count":1,
///  "total_entity_count":12,
///  "matches":[
///    {"name":"MergeQueue","type":"component","updated_at":"2026-08-07T14:03:11Z",
///     "observations":[{"id":7,"text":"Serializes worktree merges."}],
///     "observation_count":3,"relation_count":2,
///     "anchors":[{"path":"Sources/NucleicCore/MergeQueue.swift","detail":null}]}],
///  "overview":{"entity_count":12,"observation_count":40,"relation_count":9,
///              "type_counts":[{"count":5,"type":"component"}],
///              "recently_updated":[{"name":"MergeQueue","type":"component",
///                                   "updated_at":"2026-08-07T14:03:11Z"}]},
///  "type_index":[{"type":"component","names":["MergeQueue"]}]}
/// ```
/// `.denied` ⇒ `{"denied":true,"message":…}`; `.failed` ⇒ `{"failed":true,"message":…}`.
public enum KnowledgeSearchReply: Sendable, Equatable {
    case denied(message: String)
    case failed(message: String)
    case result(KnowledgeSearchResult)

    public func wireJSON() -> String {
        switch self {
        case .denied(let message):
            return KnowledgeWire.denied(message)
        case .failed(let message):
            return KnowledgeWire.failed(message)
        case .result(let result):
            var object: [String: JSONValue] = [
                "ok": .bool(true),
                "match_count": KnowledgeWire.count(result.matches.count),
                "total_entity_count": KnowledgeWire.count(result.totalEntityCount),
                "matches": .array(result.matches.map { $0.jsonValue() }),
            ]
            if let overview = result.overview {
                object["overview"] = overview.jsonValue()
            }
            if let typeIndex = result.typeIndex {
                object["type_index"] = .array(typeIndex.map { $0.jsonValue() })
            }
            return JSONValue.object(object).canonicalString()
        }
    }
}

// MARK: - Get

/// One entity in full: every observation with its id, every edge at either end with the neighbor's
/// name and the direction, and every anchor.
public struct KnowledgeEntityDetail: Sendable, Equatable {
    public let name: String
    public let type: String
    public let createdAt: Date
    public let updatedAt: Date
    public let observations: [KnowledgeObservationRef]
    public let relations: [KnowledgeRelationRef]
    public let anchors: [KnowledgeAnchor]

    public init(
        name: String, type: String, createdAt: Date, updatedAt: Date,
        observations: [KnowledgeObservationRef] = [], relations: [KnowledgeRelationRef] = [],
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

    public func jsonValue() -> JSONValue {
        .object([
            "found": .bool(true),
            "name": .string(name),
            "type": .string(type),
            "created_at": KnowledgeWire.timestampValue(createdAt),
            "updated_at": KnowledgeWire.timestampValue(updatedAt),
            "observations": .array(observations.map { $0.jsonValue() }),
            "relations": .array(relations.map { $0.jsonValue() }),
            "anchors": .array(anchors.map { $0.jsonValue() }),
        ])
    }
}

/// What `get` found for one requested name. A miss is not an error: it carries the nearest existing
/// names so the agent can retry with the right spelling instead of concluding nothing is recorded.
public enum KnowledgeGetEntry: Sendable, Equatable {
    case found(KnowledgeEntityDetail)
    case notFound(name: String, suggestions: [String])

    /// The name this entry answers for.
    public var requestedName: String {
        switch self {
        case .found(let detail): detail.name
        case .notFound(let name, _): name
        }
    }

    public func jsonValue() -> JSONValue {
        switch self {
        case .found(let detail):
            return detail.jsonValue()
        case .notFound(let name, let suggestions):
            return .object([
                "found": .bool(false),
                "name": .string(name),
                "suggestions": .array(suggestions.map(JSONValue.string)),
            ])
        }
    }
}

/// The payload of a successful get: one entry per requested name, in request order.
public struct KnowledgeGetResult: Sendable, Equatable {
    public let entries: [KnowledgeGetEntry]

    public init(entries: [KnowledgeGetEntry]) {
        self.entries = entries
    }
}

/// The result of `nucleic_knowledge_get`.
///
/// **Wire shape — `.result`** (`entities` is in request order; each element is either the found or
/// the not-found shape):
/// ```json
/// {"ok":true,
///  "entities":[
///    {"found":true,"name":"MergeQueue","type":"component",
///     "created_at":"2026-08-01T09:00:00Z","updated_at":"2026-08-07T14:03:11Z",
///     "observations":[{"id":7,"text":"Serializes worktree merges."}],
///     "relations":[{"direction":"outgoing","type":"depends_on",
///                   "neighbor":"WorktreeMerge","neighbor_type":"component"}],
///     "anchors":[{"path":"Sources/NucleicCore/MergeQueue.swift","detail":"enqueue()"}]},
///    {"found":false,"name":"MergeQeue","suggestions":["MergeQueue"]}]}
/// ```
/// `.denied` ⇒ `{"denied":true,"message":…}`; `.failed` ⇒ `{"failed":true,"message":…}`.
public enum KnowledgeGetReply: Sendable, Equatable {
    case denied(message: String)
    case failed(message: String)
    case result(KnowledgeGetResult)

    public func wireJSON() -> String {
        switch self {
        case .denied(let message):
            return KnowledgeWire.denied(message)
        case .failed(let message):
            return KnowledgeWire.failed(message)
        case .result(let result):
            return JSONValue.object([
                "ok": .bool(true),
                "entities": .array(result.entries.map { $0.jsonValue() }),
            ]).canonicalString()
        }
    }
}

// MARK: - Add

/// What an add actually did. The three name lists are disjoint — no name appears in two of them,
/// and none repeats within one, with names compared the way the store compares them (case folded,
/// so naming an entity `MergeQueue` and again `mergequeue` in a single call reports it once) — and
/// together they account for every entity the call touched. Named explicitly so the agent can tell
/// "I created this" from "this was already here" from "I only mentioned this as a relation endpoint
/// and it was conjured for me".
/// The skipped counts report exact-duplicate suppression, so re-running an add is visibly a no-op
/// rather than silently doubling the graph.
public struct KnowledgeAddResult: Sendable, Equatable {
    /// Entities named in `entities` that did not exist and were created.
    public let createdEntities: [String]
    /// Entities named in `entities` that already existed and were extended.
    public let existingEntities: [String]
    /// Entities that existed only as a relation endpoint and were created to satisfy it.
    public let autoCreatedEntities: [String]
    public let addedObservations: Int
    public let skippedDuplicateObservations: Int
    public let addedRelations: Int
    public let skippedDuplicateRelations: Int
    public let addedAnchors: Int
    /// Degree-zero entities after the write, capped by the store. This deliberately includes old
    /// unlinked nodes as well as new ones: every mutation is a chance for the agent to repair the
    /// surrounding graph rather than unknowingly adding another disconnected island.
    public let unlinkedEntities: [String]
    /// Whole-graph count, so a capped `unlinkedEntities` list is visibly incomplete.
    public let unlinkedEntityCount: Int

    public init(
        createdEntities: [String] = [], existingEntities: [String] = [],
        autoCreatedEntities: [String] = [], addedObservations: Int = 0,
        skippedDuplicateObservations: Int = 0, addedRelations: Int = 0,
        skippedDuplicateRelations: Int = 0, addedAnchors: Int = 0,
        unlinkedEntities: [String] = [], unlinkedEntityCount: Int = 0
    ) {
        self.createdEntities = createdEntities
        self.existingEntities = existingEntities
        self.autoCreatedEntities = autoCreatedEntities
        self.addedObservations = addedObservations
        self.skippedDuplicateObservations = skippedDuplicateObservations
        self.addedRelations = addedRelations
        self.skippedDuplicateRelations = skippedDuplicateRelations
        self.addedAnchors = addedAnchors
        self.unlinkedEntities = unlinkedEntities
        self.unlinkedEntityCount = unlinkedEntityCount
    }
}

/// The result of `nucleic_knowledge_add`.
///
/// **Wire shape — `.result`**:
/// ```json
/// {"ok":true,
///  "created_entities":["MergeQueue"],
///  "existing_entities":[],
///  "auto_created_entities":["WorktreeMerge"],
///  "added_observations":2,
///  "skipped_duplicate_observations":1,
///  "added_relations":1,
///  "skipped_duplicate_relations":0,
///  "added_anchors":1,
///  "unlinked_entity_count":0,
///  "unlinked_entities":[]}
/// ```
/// `.denied` ⇒ `{"denied":true,"message":…}`; `.failed` ⇒ `{"failed":true,"message":…}`.
public enum KnowledgeAddReply: Sendable, Equatable {
    case denied(message: String)
    case failed(message: String)
    case result(KnowledgeAddResult)

    public func wireJSON() -> String {
        switch self {
        case .denied(let message):
            return KnowledgeWire.denied(message)
        case .failed(let message):
            return KnowledgeWire.failed(message)
        case .result(let result):
            return JSONValue.object([
                "ok": .bool(true),
                "created_entities": .array(result.createdEntities.map(JSONValue.string)),
                "existing_entities": .array(result.existingEntities.map(JSONValue.string)),
                "auto_created_entities": .array(result.autoCreatedEntities.map(JSONValue.string)),
                "added_observations": KnowledgeWire.count(result.addedObservations),
                "skipped_duplicate_observations": KnowledgeWire.count(
                    result.skippedDuplicateObservations),
                "added_relations": KnowledgeWire.count(result.addedRelations),
                "skipped_duplicate_relations": KnowledgeWire.count(
                    result.skippedDuplicateRelations),
                "added_anchors": KnowledgeWire.count(result.addedAnchors),
                "unlinked_entity_count": KnowledgeWire.count(result.unlinkedEntityCount),
                "unlinked_entities": .array(result.unlinkedEntities.map(JSONValue.string)),
            ]).canonicalString()
        }
    }
}

// MARK: - Edit

/// What happened to one edit operation. `applied` carries a short human-readable description of the
/// change ("renamed MergeQueue → MergeCoordinator"); `failed` carries why it could not be done
/// ("no entity named MergeQeue"). One failure never stops the rest of the batch.
public enum KnowledgeEditOutcome: Sendable, Equatable {
    case applied(description: String)
    case failed(reason: String)

    public var isApplied: Bool {
        if case .applied = self { return true }
        return false
    }

    public func jsonValue() -> JSONValue {
        switch self {
        case .applied(let description):
            return .object(["ok": .bool(true), "description": .string(description)])
        case .failed(let reason):
            return .object(["ok": .bool(false), "reason": .string(reason)])
        }
    }
}

/// The payload of a successful edit call: one outcome per requested operation, in request order.
/// "Successful" means the batch was processed — individual operations may still have failed.
public struct KnowledgeEditResult: Sendable, Equatable {
    public let outcomes: [KnowledgeEditOutcome]
    public let unlinkedEntities: [String]
    public let unlinkedEntityCount: Int

    public init(
        outcomes: [KnowledgeEditOutcome], unlinkedEntities: [String] = [],
        unlinkedEntityCount: Int = 0
    ) {
        self.outcomes = outcomes
        self.unlinkedEntities = unlinkedEntities
        self.unlinkedEntityCount = unlinkedEntityCount
    }

    public var appliedCount: Int { outcomes.filter(\.isApplied).count }
    public var failedCount: Int { outcomes.count - appliedCount }
}

/// The result of `nucleic_knowledge_edit`.
///
/// **Wire shape — `.result`** (`operations` is in request order; `ok` is true when the batch ran,
/// even if some operations failed — read `failed_count`):
/// ```json
/// {"ok":true,
///  "applied_count":1,
///  "failed_count":1,
///  "unlinked_entity_count":0,
///  "unlinked_entities":[],
///  "operations":[
///    {"ok":true,"description":"renamed MergeQueue -> MergeCoordinator"},
///    {"ok":false,"reason":"no observation with id 99"}]}
/// ```
/// `.denied` ⇒ `{"denied":true,"message":…}`; `.failed` ⇒ `{"failed":true,"message":…}`.
public enum KnowledgeEditReply: Sendable, Equatable {
    case denied(message: String)
    case failed(message: String)
    case result(KnowledgeEditResult)

    public func wireJSON() -> String {
        switch self {
        case .denied(let message):
            return KnowledgeWire.denied(message)
        case .failed(let message):
            return KnowledgeWire.failed(message)
        case .result(let result):
            return JSONValue.object([
                "ok": .bool(true),
                "applied_count": KnowledgeWire.count(result.appliedCount),
                "failed_count": KnowledgeWire.count(result.failedCount),
                "operations": .array(result.outcomes.map { $0.jsonValue() }),
                "unlinked_entity_count": KnowledgeWire.count(result.unlinkedEntityCount),
                "unlinked_entities": .array(result.unlinkedEntities.map(JSONValue.string)),
            ]).canonicalString()
        }
    }
}

// MARK: - Handler bundle

/// The per-run tool bridge for the knowledge graph, threaded AppStore → SessionController → backend
/// → MCP server on `RunSpec`, in the same closure-bundle style as ``MeshMessagingHandlers``. Nil on
/// a `RunSpec` means the four tools are not exposed to that run at all.
///
/// Each closure takes a parsed request and returns a reply the server serializes with `wireJSON()`.
/// None of them throw: refusal is `.denied` and store trouble is `.failed`, so an agent always gets
/// a readable tool result rather than a transport error.
public struct KnowledgeToolHandlers: Sendable {
    public let search: @Sendable (KnowledgeSearchRequest) async -> KnowledgeSearchReply
    public let get: @Sendable (KnowledgeGetRequest) async -> KnowledgeGetReply
    public let add: @Sendable (KnowledgeAddRequest) async -> KnowledgeAddReply
    public let edit: @Sendable (KnowledgeEditRequest) async -> KnowledgeEditReply

    public init(
        search: @escaping @Sendable (KnowledgeSearchRequest) async -> KnowledgeSearchReply,
        get: @escaping @Sendable (KnowledgeGetRequest) async -> KnowledgeGetReply,
        add: @escaping @Sendable (KnowledgeAddRequest) async -> KnowledgeAddReply,
        edit: @escaping @Sendable (KnowledgeEditRequest) async -> KnowledgeEditReply
    ) {
        self.search = search
        self.get = get
        self.add = add
        self.edit = edit
    }
}
