import Foundation
import GRDB

/// The storage engine behind the per-project knowledge graph (`KnowledgeTypes.swift`).
///
/// One SQLite file per project, opened WAL-mode through a `DatabasePool` (or an in-memory
/// `DatabaseQueue` for tests), wrapped in an actor so the four MCP tools can hammer it from any
/// number of concurrent runs without a lock discipline of their own. The schema is four ordinary
/// tables — `entity`, `observation`, `relation`, `anchor` — plus an FTS5 index kept in sync by
/// triggers.
///
/// **Matching is defined as case-insensitive substring containment** of any whitespace-separated
/// query token, in an entity's name, its type, or one of its observations' text — where "case
/// insensitive" is ``nameKey(_:)``, the store's one folding authority. That definition, not the
/// index, is the contract, and it holds on both sides of the wall: the LIKE scan folds its columns
/// through the same function (registered as the `nucleic_fold` SQLite function), so it is complete
/// with respect to the contract, and every FTS candidate is re-verified in Swift against the same
/// predicate before it can reach a reply. FTS5's tokenizer only *approximates* substrings — it
/// finds whole words and word prefixes, and its unicode61 tokenizer folds diacritics away, so it
/// would otherwise let `cafe` match `café au lait` — hence the re-verification. Search therefore
/// returns exactly the same rows whether or not the index exists. The index is created and
/// trigger-maintained from the first migration because retrofitting triggers onto a populated
/// table is the expensive case — and if the SQLite build has no FTS5 module at all, creation is
/// caught, ``ftsEnabled`` stays false, and the public API behaves exactly the same way.
public actor KnowledgeStore {
    /// How many entity names the overview's type index lists per type. The truncation is invisible
    /// on the wire (``KnowledgeTypeIndexEntry`` carries names, not a total), so the cap is set
    /// generously: 25 names is a readable block, and the digest's `type_counts` next to it already
    /// tells the agent when a type holds more entities than the index listed.
    public static let typeIndexNamesPerType = 25
    /// How many entities ``digest()`` reports as recently updated. The briefing shows five
    /// (`KnowledgeDigest.briefingRecentLimit`); the extra headroom is for the overview reply.
    public static let digestRecentLimit = 10
    /// How many near-miss names a `get` miss suggests.
    public static let suggestionLimit = 5
    /// Mutation replies and the session briefing surface disconnected nodes for repair. Keep the
    /// names bounded while reporting the uncapped count beside them.
    public static let unlinkedEntityReportLimit = 50

    private let writer: any DatabaseWriter
    /// Injectable clock. Every timestamp in one call comes from a single reading, so an add's rows
    /// share an instant and tests can pin exact dates.
    private let now: @Sendable () -> Date
    /// False when this SQLite build could not create the FTS5 virtual tables. Search then runs on
    /// the LIKE scan alone, which is the authoritative path in either case. Internal rather than
    /// private so a test can prove the two paths answer identically instead of assuming it.
    let ftsEnabled: Bool

    // MARK: - Lifecycle

    /// Opens (creating and migrating as needed) the store at `databasePath`, creating the parent
    /// directory first. WAL-mode `DatabasePool`, so a reader never blocks the writer.
    public init(databasePath: String, now: @escaping @Sendable () -> Date = Date.init) throws {
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: databasePath).deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try self.init(
            writer: try DatabasePool(path: databasePath, configuration: Self.configuration()),
            now: now)
    }

    /// An in-memory store — the constructor tests use. Nothing is persisted; the graph dies with
    /// the instance.
    public static func inMemory(
        now: @escaping @Sendable () -> Date = Date.init
    ) throws -> KnowledgeStore {
        try KnowledgeStore(writer: try DatabaseQueue(configuration: configuration()), now: now)
    }

    /// An in-memory store that pretends this SQLite build has no FTS5 module, so tests can drive
    /// the LIKE-only path on a build that does have it. Internal: the only reason to ask for a
    /// store with a deliberately degraded index is to prove the two paths answer identically.
    static func inMemoryWithoutFullTextIndex(
        now: @escaping @Sendable () -> Date = Date.init
    ) throws -> KnowledgeStore {
        try KnowledgeStore(
            writer: try DatabaseQueue(configuration: configuration()), now: now,
            fullTextIndex: false)
    }

    /// Foreign keys on, and ``nameKey(_:)`` exposed to SQL as `nucleic_fold` so the LIKE scan folds
    /// case exactly the way Swift does. SQLite's own `lower()` is ASCII-only, which would leave the
    /// scan blind to `CAFÉ` while the Swift-side check saw it.
    private static func configuration() -> Configuration {
        var config = Configuration()
        let fold = DatabaseFunction("nucleic_fold", argumentCount: 1, pure: true) { values in
            guard let text = String.fromDatabaseValue(values[0]) else { return nil }
            return KnowledgeStore.nameKey(text)
        }
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
            db.add(function: fold)
        }
        return config
    }

    private init(
        writer: any DatabaseWriter, now: @escaping @Sendable () -> Date, fullTextIndex: Bool = true
    ) throws {
        self.writer = writer
        self.now = now
        try Self.migrator.migrate(writer)
        self.ftsEnabled = fullTextIndex ? Self.configureFullTextIndex(writer) : false
    }

    /// Releases the underlying SQLite connections. Best-effort: the pool also closes on
    /// deallocation, so a caller that simply drops the store leaks nothing.
    public func close() throws {
        try writer.close()
    }

    // MARK: - Schema

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1-knowledge") { db in
            // AUTOINCREMENT rather than a bare rowid: observation ids are handed to the agent and
            // used to edit rows later, and a reused rowid would silently retarget a stale id at a
            // different fact.
            try db.execute(sql: """
                CREATE TABLE entity (
                  id INTEGER PRIMARY KEY AUTOINCREMENT,
                  name TEXT NOT NULL,
                  name_key TEXT NOT NULL,
                  type TEXT NOT NULL DEFAULT '',
                  created_at DATETIME NOT NULL,
                  updated_at DATETIME NOT NULL
                );
                """)
            // Names are the agent's handle on the graph and it will not remember the casing it
            // used last week — so uniqueness is case-insensitive, enforced by the index rather
            // than by a read-then-write race in Swift. The key is `nameKey(name)` rather than
            // `name COLLATE NOCASE`: NOCASE folds ASCII only, so it would let `Café` and `CAFÉ`
            // become two entities that every Swift-side comparison then treats as one.
            try db.execute(sql: "CREATE UNIQUE INDEX idx_entity_name ON entity(name_key);")
            try db.execute(sql: "CREATE INDEX idx_entity_type ON entity(type COLLATE NOCASE);")
            try db.execute(sql: "CREATE INDEX idx_entity_updated ON entity(updated_at);")

            try db.execute(sql: """
                CREATE TABLE observation (
                  id INTEGER PRIMARY KEY AUTOINCREMENT,
                  entity_id INTEGER NOT NULL REFERENCES entity(id) ON DELETE CASCADE,
                  text TEXT NOT NULL,
                  created_by_session TEXT,
                  created_at DATETIME NOT NULL
                );
                """)
            try db.execute(sql:
                "CREATE INDEX idx_observation_entity ON observation(entity_id, id);")

            try db.execute(sql: """
                CREATE TABLE relation (
                  id INTEGER PRIMARY KEY AUTOINCREMENT,
                  from_entity_id INTEGER NOT NULL REFERENCES entity(id) ON DELETE CASCADE,
                  to_entity_id INTEGER NOT NULL REFERENCES entity(id) ON DELETE CASCADE,
                  type TEXT NOT NULL,
                  created_by_session TEXT,
                  created_at DATETIME NOT NULL,
                  UNIQUE(from_entity_id, to_entity_id, type)
                );
                """)
            try db.execute(sql: "CREATE INDEX idx_relation_to ON relation(to_entity_id);")

            try db.execute(sql: """
                CREATE TABLE anchor (
                  id INTEGER PRIMARY KEY AUTOINCREMENT,
                  entity_id INTEGER NOT NULL REFERENCES entity(id) ON DELETE CASCADE,
                  path TEXT NOT NULL,
                  detail TEXT,
                  created_at DATETIME NOT NULL,
                  UNIQUE(entity_id, path)
                );
                """)
            try db.execute(sql: "CREATE INDEX idx_anchor_path ON anchor(path);")
        }
        return migrator
    }

    /// Creates the FTS5 tables and their sync triggers if they are absent, returning whether the
    /// index is usable. Deliberately **not** a migration: a SQLite build without the FTS5 module
    /// would fail the migration and leave the whole store unopenable, when the correct answer is
    /// to run without the index. A store first opened without FTS5 picks the index up (and
    /// rebuilds it from the existing rows) the next time it is opened on a build that has it.
    private static func configureFullTextIndex(_ writer: any DatabaseWriter) -> Bool {
        do {
            return try writer.write { db in
                let existed = try db.tableExists("observation_fts")
                if !existed {
                    try db.execute(sql: """
                        CREATE VIRTUAL TABLE observation_fts USING fts5(
                          text, content='observation', content_rowid='id');
                        """)
                    try db.execute(sql: """
                        CREATE VIRTUAL TABLE entity_fts USING fts5(
                          name, type, content='entity', content_rowid='id');
                        """)
                    // External-content FTS5: the base tables hold the text, the triggers keep the
                    // index's postings in step. The 'delete' command form is how an
                    // external-content table retracts a row it no longer owns the content of.
                    try db.execute(sql: """
                        CREATE TRIGGER observation_fts_ai AFTER INSERT ON observation BEGIN
                          INSERT INTO observation_fts(rowid, text) VALUES (new.id, new.text);
                        END;
                        """)
                    try db.execute(sql: """
                        CREATE TRIGGER observation_fts_ad AFTER DELETE ON observation BEGIN
                          INSERT INTO observation_fts(observation_fts, rowid, text)
                            VALUES ('delete', old.id, old.text);
                        END;
                        """)
                    try db.execute(sql: """
                        CREATE TRIGGER observation_fts_au AFTER UPDATE ON observation BEGIN
                          INSERT INTO observation_fts(observation_fts, rowid, text)
                            VALUES ('delete', old.id, old.text);
                          INSERT INTO observation_fts(rowid, text) VALUES (new.id, new.text);
                        END;
                        """)
                    try db.execute(sql: """
                        CREATE TRIGGER entity_fts_ai AFTER INSERT ON entity BEGIN
                          INSERT INTO entity_fts(rowid, name, type) VALUES (new.id, new.name, new.type);
                        END;
                        """)
                    try db.execute(sql: """
                        CREATE TRIGGER entity_fts_ad AFTER DELETE ON entity BEGIN
                          INSERT INTO entity_fts(entity_fts, rowid, name, type)
                            VALUES ('delete', old.id, old.name, old.type);
                        END;
                        """)
                    try db.execute(sql: """
                        CREATE TRIGGER entity_fts_au AFTER UPDATE ON entity BEGIN
                          INSERT INTO entity_fts(entity_fts, rowid, name, type)
                            VALUES ('delete', old.id, old.name, old.type);
                          INSERT INTO entity_fts(rowid, name, type) VALUES (new.id, new.name, new.type);
                        END;
                        """)
                    // Rows written before the index existed are invisible to it until rebuilt.
                    // On a fresh store this is a no-op over zero rows.
                    try db.execute(sql: "INSERT INTO observation_fts(observation_fts) VALUES('rebuild');")
                    try db.execute(sql: "INSERT INTO entity_fts(entity_fts) VALUES('rebuild');")
                }
                return true
            }
        } catch {
            return false
        }
    }

    // MARK: - Search

    /// Every distinct repo-relative file anchor in the graph. This is intentionally a narrow
    /// index API rather than a whole-graph export: project-misroute detection needs file identity,
    /// not entity observations or relations.
    public func anchorPaths() async throws -> [String] {
        try await writer.read { db in
            try String.fetchAll(db, sql: "SELECT DISTINCT path FROM anchor ORDER BY path")
        }
    }

    public func search(_ request: KnowledgeSearchRequest) async throws -> KnowledgeSearchResult {
        let fts = ftsEnabled
        let limit = request.limit
        let typeFilter = Self.nonEmpty(request.entityType)
        let pathFilter = Self.nonEmpty(request.path)
        let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tokens = Self.tokens(of: query)
        let isOverview = request.isOverview

        return try await writer.read { db in
            let total = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM entity") ?? 0

            if isOverview {
                // No query: the answer is the shape of the graph, not a page of it. Filters still
                // narrow — "everything of type decision" is a legitimate browse — but with nothing
                // to rank by, the listing is simply most-recently-updated first.
                var matches: [KnowledgeSearchMatch] = []
                if typeFilter != nil || pathFilter != nil {
                    let ids = try Self.filteredEntityIDs(
                        db, entityType: typeFilter, path: pathFilter, limit: limit)
                    matches = try Self.buildMatches(db, ids: ids, matched: [:])
                }
                return KnowledgeSearchResult(
                    matches: matches, totalEntityCount: total,
                    overview: try Self.digest(db), typeIndex: try Self.typeIndex(db))
            }

            guard !tokens.isEmpty else {
                return KnowledgeSearchResult(matches: [], totalEntityCount: total)
            }

            // Candidates: entities whose name/type contains a token, plus entities owning an
            // observation that does. `matched` remembers which observations hit, so a match can
            // lead with the text that earned it.
            let observationHits = try Self.matchingObservations(db, tokens: tokens, fts: fts)
            var matched: [Int64: Set<Int64>] = [:]
            for (observationID, entityID) in observationHits {
                matched[entityID, default: []].insert(observationID)
            }
            var candidates = Set(observationHits.values)
            candidates.formUnion(try Self.matchingEntityIDs(db, tokens: tokens, fts: fts))
            guard !candidates.isEmpty else {
                return KnowledgeSearchResult(matches: [], totalEntityCount: total)
            }

            let allowed = try Self.applyFilters(
                db, ids: Array(candidates), entityType: typeFilter, path: pathFilter)
            let entities = try Self.loadEntities(db, ids: Array(allowed))

            var ranked: [(tier: Int, entity: EntityRecord)] = []
            for entity in entities.values {
                guard let tier = Self.tier(
                    entity: entity, query: query, tokens: tokens,
                    hasObservationMatch: matched[entity.id] != nil)
                else { continue }
                ranked.append((tier, entity))
            }
            ranked.sort { lhs, rhs in
                if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
                if lhs.entity.updatedAt != rhs.entity.updatedAt {
                    return lhs.entity.updatedAt > rhs.entity.updatedAt
                }
                let l = Self.nameKey(lhs.entity.name), r = Self.nameKey(rhs.entity.name)
                if l != r { return l < r }
                return lhs.entity.id < rhs.entity.id
            }

            let page = ranked.prefix(limit).map(\.entity.id)
            return KnowledgeSearchResult(
                matches: try Self.buildMatches(db, ids: Array(page), matched: matched),
                totalEntityCount: total)
        }
    }

    /// Where an entity places in the ranking, or nil when it does not actually match. Name hits
    /// beat type hits beat observation hits, because the agent searched for a *thing* and the
    /// thing's own name is the strongest evidence it found it.
    ///
    /// This is also the entity-side re-verification of the candidate set: an FTS5 hit that the
    /// contract does not consider a match (its tokenizer folds diacritics, so `cafe` finds `café`)
    /// falls out here with a nil tier. Tier 0 is name *equality*, so it asks ``nameKey(_:)``.
    private static func tier(
        entity: EntityRecord, query: String, tokens: [String], hasObservationMatch: Bool
    ) -> Int? {
        let name = nameKey(entity.name)
        let type = nameKey(entity.type)
        if name == nameKey(query) { return 0 }
        if !tokens.isEmpty, tokens.allSatisfy({ name.contains($0) }) { return 1 }
        if tokens.contains(where: { name.contains($0) }) { return 2 }
        if !type.isEmpty, tokens.contains(where: { type.contains($0) }) { return 3 }
        if hasObservationMatch { return 4 }
        return nil
    }

    // MARK: - Get

    public func get(_ request: KnowledgeGetRequest) async throws -> KnowledgeGetResult {
        let names = request.names
        return try await writer.read { db in
            var entries: [KnowledgeGetEntry] = []
            for name in names {
                guard let entity = try Self.entity(db, named: name) else {
                    entries.append(.notFound(
                        name: name, suggestions: try Self.suggestions(db, for: name)))
                    continue
                }
                let observations = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT id, text FROM observation WHERE entity_id = ?
                        ORDER BY created_at, id
                        """,
                    arguments: [entity.id]
                ).map { KnowledgeObservationRef(id: $0["id"], text: $0["text"]) }

                var relations = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT r.type AS type, e.name AS name, e.type AS neighbor_type
                        FROM relation r JOIN entity e ON e.id = r.to_entity_id
                        WHERE r.from_entity_id = ? ORDER BY e.name, r.type
                        """,
                    arguments: [entity.id]
                ).map {
                    KnowledgeRelationRef(
                        direction: .outgoing, type: $0["type"], neighborName: $0["name"],
                        neighborType: $0["neighbor_type"])
                }
                relations += try Row.fetchAll(
                    db,
                    sql: """
                        SELECT r.type AS type, e.name AS name, e.type AS neighbor_type
                        FROM relation r JOIN entity e ON e.id = r.from_entity_id
                        WHERE r.to_entity_id = ? ORDER BY e.name, r.type
                        """,
                    arguments: [entity.id]
                ).map {
                    KnowledgeRelationRef(
                        direction: .incoming, type: $0["type"], neighborName: $0["name"],
                        neighborType: $0["neighbor_type"])
                }

                entries.append(.found(KnowledgeEntityDetail(
                    name: entity.name, type: entity.type, createdAt: entity.createdAt,
                    updatedAt: entity.updatedAt, observations: observations,
                    relations: relations, anchors: try Self.anchors(db, entityID: entity.id))))
            }
            return KnowledgeGetResult(entries: entries)
        }
    }

    /// Nearest existing names to one that missed. Containment first (the agent typed a fragment or
    /// a longer phrase), then edit distance, so `MergeQeue` still finds `MergeQueue`. Deliberately
    /// crude and entirely deterministic — this is a "did you mean", not a search.
    private static func suggestions(_ db: Database, for name: String) throws -> [String] {
        let needle = nameKey(name)
        guard !needle.isEmpty else { return [] }
        // Compared on the stored key, so the near-miss search folds names exactly the way the
        // lookup that just missed did; `name` comes along only because it is what we show back.
        let all = try Row.fetchAll(db, sql: "SELECT name, name_key FROM entity ORDER BY name_key")
        // Beyond a third of the typed name in edits it is a different word, not a typo.
        let tolerance = max(2, needle.count / 3)
        var scored: [(rank: Int, distance: Int, key: String, name: String)] = []
        for row in all {
            let candidate: String = row["name"], key: String = row["name_key"]
            if key.contains(needle) || needle.contains(key) {
                scored.append((0, abs(key.count - needle.count), key, candidate))
                continue
            }
            let distance = levenshtein(key, needle)
            if distance <= tolerance { scored.append((1, distance, key, candidate)) }
        }
        scored.sort { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            if lhs.distance != rhs.distance { return lhs.distance < rhs.distance }
            return lhs.key < rhs.key
        }
        return scored.prefix(suggestionLimit).map(\.name)
    }

    private static func levenshtein(_ a: String, _ b: String) -> Int {
        let x = Array(a), y = Array(b)
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var previous = Array(0...y.count)
        var current = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            current[0] = i
            for j in 1...y.count {
                let cost = x[i - 1] == y[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return previous[y.count]
    }

    // MARK: - Add

    public func add(
        _ request: KnowledgeAddRequest, sessionID: String? = nil
    ) async throws -> KnowledgeAddResult {
        let stamp = now()
        return try await writer.write { db in
            var created: [String] = [], existing: [String] = [], autoCreated: [String] = []
            var addedObservations = 0, skippedObservations = 0
            var addedRelations = 0, skippedRelations = 0, addedAnchors = 0

            for upsert in request.entities {
                let name = upsert.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }

                let entityID: Int64
                if let found = try Self.entity(db, named: name) {
                    entityID = found.id
                    // `type` is create-only by contract: a careless add must never reclassify a
                    // graph the agent spent a week curating. `setEntityType` is the way in.
                    //
                    // Naming the same entity twice in one request lands here on the second pass —
                    // including right after this call created it — so "existing" is claimed only
                    // when no other bucket already owns the name. The three lists are disjoint by
                    // contract, and the comparison folds because the lookup above did.
                    if !Self.contains(created, found.name), !Self.contains(existing, found.name),
                       !Self.contains(autoCreated, found.name) {
                        existing.append(found.name)
                    }
                } else {
                    let type = upsert.type?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    try db.execute(
                        sql: """
                            INSERT INTO entity (name, name_key, type, created_at, updated_at)
                            VALUES (?, ?, ?, ?, ?)
                            """,
                        arguments: [name, Self.nameKey(name), type, stamp, stamp])
                    entityID = db.lastInsertedRowID
                    if !Self.contains(created, name) { created.append(name) }
                }

                var touched = false
                // Exact-duplicate suppression is case-sensitive on the trimmed text: "Uses WAL."
                // and "uses wal." are different claims, and collapsing them would silently drop
                // one. Re-running the same add is still a visible no-op.
                var seen = Set(try String.fetchAll(
                    db, sql: "SELECT text FROM observation WHERE entity_id = ?",
                    arguments: [entityID]))
                for raw in upsert.observations {
                    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    guard !seen.contains(text) else { skippedObservations += 1; continue }
                    seen.insert(text)
                    try db.execute(
                        sql: """
                            INSERT INTO observation (entity_id, text, created_by_session, created_at)
                            VALUES (?, ?, ?, ?)
                            """,
                        arguments: [entityID, text, sessionID, stamp])
                    addedObservations += 1
                    touched = true
                }

                for anchor in upsert.anchors {
                    let path = anchor.path.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !path.isEmpty else { continue }
                    let detail = Self.nonEmpty(anchor.detail)
                    // INSERT OR IGNORE against the (entity, path) unique index: re-anchoring is a
                    // no-op rather than an error, and the changes count says which it was.
                    try db.execute(
                        sql: """
                            INSERT OR IGNORE INTO anchor (entity_id, path, detail, created_at)
                            VALUES (?, ?, ?, ?)
                            """,
                        arguments: [entityID, path, detail, stamp])
                    if db.changesCount > 0 { addedAnchors += 1; touched = true }
                }

                if touched { try Self.touch(db, entityID: entityID, at: stamp) }
            }

            for relation in request.relations {
                let type = relation.type.trimmingCharacters(in: .whitespacesAndNewlines)
                let fromName = relation.from.trimmingCharacters(in: .whitespacesAndNewlines)
                let toName = relation.to.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !type.isEmpty, !fromName.isEmpty, !toName.isEmpty else { continue }

                // An edge is worth recording even when its endpoints are not yet described, so a
                // missing end is conjured (untyped) rather than refused — and reported, so the
                // agent knows a bare node now exists that it may want to flesh out.
                let from = try Self.resolveOrCreate(db, name: fromName, at: stamp, into: &autoCreated)
                let to = try Self.resolveOrCreate(db, name: toName, at: stamp, into: &autoCreated)
                try db.execute(
                    sql: """
                        INSERT OR IGNORE INTO relation
                          (from_entity_id, to_entity_id, type, created_by_session, created_at)
                        VALUES (?, ?, ?, ?, ?)
                        """,
                    arguments: [from, to, type, sessionID, stamp])
                if db.changesCount > 0 {
                    addedRelations += 1
                    try Self.touch(db, entityID: from, at: stamp)
                    try Self.touch(db, entityID: to, at: stamp)
                } else {
                    skippedRelations += 1
                }
            }

            // A name conjured for a relation is reported once, in the auto-created bucket only —
            // the three lists are disjoint by contract.
            autoCreated.removeAll { Self.contains(created, $0) || Self.contains(existing, $0) }
            let connectivity = try Self.connectivitySummary(db)
            return KnowledgeAddResult(
                createdEntities: created, existingEntities: existing,
                autoCreatedEntities: autoCreated, addedObservations: addedObservations,
                skippedDuplicateObservations: skippedObservations, addedRelations: addedRelations,
                skippedDuplicateRelations: skippedRelations, addedAnchors: addedAnchors,
                unlinkedEntities: connectivity.names, unlinkedEntityCount: connectivity.count)
        }
    }

    private static func resolveOrCreate(
        _ db: Database, name: String, at stamp: Date, into autoCreated: inout [String]
    ) throws -> Int64 {
        if let found = try entity(db, named: name) { return found.id }
        try db.execute(
            sql: """
                INSERT INTO entity (name, name_key, type, created_at, updated_at)
                VALUES (?, ?, '', ?, ?)
                """,
            arguments: [name, nameKey(name), stamp, stamp])
        if !contains(autoCreated, name) { autoCreated.append(name) }
        return db.lastInsertedRowID
    }

    /// Whether a reported-name list already holds this name, folded the one way names are compared.
    private static func contains(_ names: [String], _ name: String) -> Bool {
        let key = nameKey(name)
        return names.contains { nameKey($0) == key }
    }

    // MARK: - Edit

    public func edit(
        _ request: KnowledgeEditRequest, sessionID: String? = nil
    ) async throws -> KnowledgeEditResult {
        var outcomes: [KnowledgeEditOutcome] = []
        for operation in request.operations {
            let stamp = now()
            do {
                // One transaction per operation, so a failure rolls back only its own partial
                // work: a batch of unrelated corrections must not be lost to one stale id.
                let description = try await writer.write { db in
                    try Self.apply(operation, db: db, at: stamp, sessionID: sessionID)
                }
                outcomes.append(.applied(description: description))
            } catch let failure as EditFailure {
                outcomes.append(.failed(reason: failure.reason))
            } catch {
                outcomes.append(.failed(reason: "\(error)"))
            }
        }
        let connectivity = try await writer.read { db in try Self.connectivitySummary(db) }
        return KnowledgeEditResult(
            outcomes: outcomes, unlinkedEntities: connectivity.names,
            unlinkedEntityCount: connectivity.count)
    }

    /// A refusal of one operation. Thrown so the enclosing transaction rolls back; caught by
    /// ``edit(_:sessionID:)`` and reported as `.failed` without disturbing the rest of the batch.
    private struct EditFailure: Error {
        let reason: String
    }

    private static func apply(
        _ operation: KnowledgeEditOperation, db: Database, at stamp: Date, sessionID: String?
    ) throws -> String {
        switch operation {
        case .renameEntity(let name, let newName):
            let entity = try require(db, named: name)
            let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw EditFailure(reason: "the new name is empty") }
            // A pure re-casing ("mergequeue" → "MergeQueue") is the same row, not a collision.
            if let clash = try self.entity(db, named: trimmed), clash.id != entity.id {
                throw EditFailure(reason: "an entity named \(clash.name) already exists")
            }
            try db.execute(
                sql: "UPDATE entity SET name = ?, name_key = ?, updated_at = ? WHERE id = ?",
                arguments: [trimmed, nameKey(trimmed), stamp, entity.id])
            return "renamed \(entity.name) -> \(trimmed)"

        case .setEntityType(let name, let type):
            let entity = try require(db, named: name)
            let trimmed = type.trimmingCharacters(in: .whitespacesAndNewlines)
            try db.execute(
                sql: "UPDATE entity SET type = ?, updated_at = ? WHERE id = ?",
                arguments: [trimmed, stamp, entity.id])
            return "set type of \(entity.name) to \(trimmed.isEmpty ? "(none)" : trimmed)"

        case .mergeEntities(let source, let target):
            return try merge(db, source: source, into: target, at: stamp)

        case .deleteEntity(let name):
            let entity = try require(db, named: name)
            // Losing an edge changes a neighbor as surely as deleting one of its own does, so the
            // survivors are touched the way `deleteRelation` touches both endpoints — otherwise
            // the digest and the search ordering keep quoting a recency that is now a lie. Read
            // the edges before the cascade eats them; a self-relation is not its own neighbor.
            let neighbors = try Int64.fetchAll(
                db,
                sql: """
                    SELECT to_entity_id FROM relation WHERE from_entity_id = ?
                    UNION
                    SELECT from_entity_id FROM relation WHERE to_entity_id = ?
                    """,
                arguments: [entity.id, entity.id])
            // The FK cascades take the observations, anchors, and both ends' relations with it.
            try db.execute(sql: "DELETE FROM entity WHERE id = ?", arguments: [entity.id])
            for neighbor in neighbors where neighbor != entity.id {
                try touch(db, entityID: neighbor, at: stamp)
            }
            return "deleted \(entity.name) and everything attached to it"

        case .updateObservation(let id, let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw EditFailure(reason: "the new text is empty") }
            guard let entityID = try Int64.fetchOne(
                db, sql: "SELECT entity_id FROM observation WHERE id = ?", arguments: [id])
            else { throw EditFailure(reason: "no observation with id \(id)") }
            // Provenance is kept: the id and the session that first recorded the claim survive an
            // in-place correction, which is the whole reason `update` exists next to delete+add.
            try db.execute(
                sql: "UPDATE observation SET text = ? WHERE id = ?", arguments: [trimmed, id])
            try touch(db, entityID: entityID, at: stamp)
            return "updated observation \(id)"

        case .deleteObservation(let id):
            guard let entityID = try Int64.fetchOne(
                db, sql: "SELECT entity_id FROM observation WHERE id = ?", arguments: [id])
            else { throw EditFailure(reason: "no observation with id \(id)") }
            try db.execute(sql: "DELETE FROM observation WHERE id = ?", arguments: [id])
            try touch(db, entityID: entityID, at: stamp)
            return "deleted observation \(id)"

        case .deleteRelation(let from, let to, let type):
            let fromEntity = try require(db, named: from)
            let toEntity = try require(db, named: to)
            let trimmed = type.trimmingCharacters(in: .whitespacesAndNewlines)
            try db.execute(
                sql: """
                    DELETE FROM relation
                    WHERE from_entity_id = ? AND to_entity_id = ? AND type = ?
                    """,
                arguments: [fromEntity.id, toEntity.id, trimmed])
            guard db.changesCount > 0 else {
                throw EditFailure(
                    reason: "no \(trimmed) relation from \(fromEntity.name) to \(toEntity.name)")
            }
            try touch(db, entityID: fromEntity.id, at: stamp)
            try touch(db, entityID: toEntity.id, at: stamp)
            return "deleted relation \(fromEntity.name) -\(trimmed)-> \(toEntity.name)"

        case .addAnchor(let name, let path, let detail):
            let entity = try require(db, named: name)
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw EditFailure(reason: "the path is empty") }
            try db.execute(
                sql: """
                    INSERT OR IGNORE INTO anchor (entity_id, path, detail, created_at)
                    VALUES (?, ?, ?, ?)
                    """,
                arguments: [entity.id, trimmed, nonEmpty(detail), stamp])
            guard db.changesCount > 0 else {
                throw EditFailure(reason: "\(entity.name) is already anchored at \(trimmed)")
            }
            try touch(db, entityID: entity.id, at: stamp)
            return "anchored \(entity.name) at \(trimmed)"

        case .removeAnchor(let name, let path):
            let entity = try require(db, named: name)
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            try db.execute(
                sql: "DELETE FROM anchor WHERE entity_id = ? AND path = ?",
                arguments: [entity.id, trimmed])
            guard db.changesCount > 0 else {
                throw EditFailure(reason: "\(entity.name) is not anchored at \(trimmed)")
            }
            try touch(db, entityID: entity.id, at: stamp)
            return "removed anchor \(trimmed) from \(entity.name)"
        }
    }

    /// Folds `source` into `target` and deletes it.
    ///
    /// Everything is **moved**, never copied and re-stamped: an observation keeps its row, so it
    /// keeps its id, its text and the session that first recorded it. A merge is a correction to the
    /// graph's shape, and it must not read afterwards as though the survivor had learned the source's
    /// facts itself at merge time.
    ///
    /// What is dropped rather than moved is everything the survivor already has — a verbatim
    /// duplicate observation, an anchor on a path it is already anchored at, a relation it already
    /// carries — plus the edges that ran *between* the two entities, which said "these two are
    /// related" and would otherwise become a self-loop asserting that a thing relates to itself.
    private static func merge(
        _ db: Database, source sourceName: String, into targetName: String, at stamp: Date
    ) throws -> String {
        let source = try require(db, named: sourceName)
        let target = try require(db, named: targetName)
        guard source.id != target.id else {
            throw EditFailure(reason: "\(target.name) cannot be merged into itself")
        }

        // Read the far ends before anything moves. An edge that changes which entity it hangs off
        // changes what is known about the entity at the other end of it, so those rows are touched
        // the way `deleteEntity` touches the survivors of its cascade — otherwise the digest keeps
        // quoting a recency that is now a lie.
        let neighbors = try Int64.fetchAll(
            db,
            sql: """
                SELECT to_entity_id FROM relation WHERE from_entity_id IN (?, ?)
                UNION
                SELECT from_entity_id FROM relation WHERE to_entity_id IN (?, ?)
                """,
            arguments: [source.id, target.id, source.id, target.id])

        // Observations. Duplicate suppression is the case-sensitive trimmed-text rule `add` uses:
        // "Uses WAL." and "uses wal." are different claims and collapsing them would silently drop
        // one.
        var known = Set(try String.fetchAll(
            db, sql: "SELECT text FROM observation WHERE entity_id = ?", arguments: [target.id]))
        var movedObservations = 0, droppedObservations = 0
        for row in try Row.fetchAll(
            db, sql: "SELECT id, text FROM observation WHERE entity_id = ? ORDER BY id",
            arguments: [source.id])
        {
            let id: Int64 = row["id"]
            let text: String = row["text"]
            if known.contains(text) {
                try db.execute(sql: "DELETE FROM observation WHERE id = ?", arguments: [id])
                droppedObservations += 1
            } else {
                known.insert(text)
                try db.execute(
                    sql: "UPDATE observation SET entity_id = ? WHERE id = ?",
                    arguments: [target.id, id])
                movedObservations += 1
            }
        }

        // Anchors. `UPDATE OR IGNORE` against the (entity, path) unique index moves what it can and
        // leaves a path the survivor already carries where it is — the leftover row goes with the
        // source in the cascade below, and the survivor keeps its own `detail` note.
        let sourceAnchors = try Int.fetchOne(
            db, sql: "SELECT COUNT(*) FROM anchor WHERE entity_id = ?", arguments: [source.id]) ?? 0
        try db.execute(
            sql: "UPDATE OR IGNORE anchor SET entity_id = ? WHERE entity_id = ?",
            arguments: [target.id, source.id])
        let movedAnchors = db.changesCount

        // Relations. The edges between the two go first, then both ends are repointed; whatever
        // still names the source afterwards lost a race with the (from, to, type) unique index and
        // is a duplicate of an edge the survivor already had.
        try db.execute(
            sql: """
                DELETE FROM relation
                WHERE (from_entity_id = ? AND to_entity_id = ?)
                   OR (from_entity_id = ? AND to_entity_id = ?)
                """,
            arguments: [source.id, target.id, target.id, source.id])
        let droppedBetween = db.changesCount
        let sourceRelations = try Int.fetchOne(
            db,
            sql: "SELECT COUNT(*) FROM relation WHERE from_entity_id = ? OR to_entity_id = ?",
            arguments: [source.id, source.id]) ?? 0
        try db.execute(
            sql: "UPDATE OR IGNORE relation SET from_entity_id = ? WHERE from_entity_id = ?",
            arguments: [target.id, source.id])
        try db.execute(
            sql: "UPDATE OR IGNORE relation SET to_entity_id = ? WHERE to_entity_id = ?",
            arguments: [target.id, source.id])
        let strandedRelations = try Int.fetchOne(
            db,
            sql: "SELECT COUNT(*) FROM relation WHERE from_entity_id = ? OR to_entity_id = ?",
            arguments: [source.id, source.id]) ?? 0
        let movedRelations = sourceRelations - strandedRelations

        // A survivor with no type of its own inherits the source's rather than losing it. The other
        // direction is left alone: a deliberate classification outranks the one being folded in.
        if target.type.isEmpty, !source.type.isEmpty {
            try db.execute(
                sql: "UPDATE entity SET type = ? WHERE id = ?", arguments: [source.type, target.id])
        }

        // The cascade takes the duplicates left behind with it.
        try db.execute(sql: "DELETE FROM entity WHERE id = ?", arguments: [source.id])
        try touch(db, entityID: target.id, at: stamp)
        for neighbor in neighbors where neighbor != source.id && neighbor != target.id {
            try touch(db, entityID: neighbor, at: stamp)
        }

        var moved: [String] = []
        if movedObservations > 0 { moved.append("\(movedObservations) observation(s)") }
        if movedAnchors > 0 { moved.append("\(movedAnchors) anchor(s)") }
        if movedRelations > 0 { moved.append("\(movedRelations) relation(s)") }
        let dropped = droppedObservations + (sourceAnchors - movedAnchors) + strandedRelations
            + droppedBetween
        var description = "merged \(source.name) into \(target.name)"
        description += moved.isEmpty ? ", which had nothing attached" : ": moved " + moved.joined(separator: ", ")
        if dropped > 0 { description += " (\(dropped) duplicate(s) dropped)" }
        return description
    }

    private static func require(_ db: Database, named name: String) throws -> EntityRecord {
        guard let entity = try entity(db, named: name) else {
            throw EditFailure(
                reason: "no entity named \(name.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return entity
    }

    // MARK: - Digest

    public func digest() async throws -> KnowledgeDigest {
        try await writer.read { db in try Self.digest(db) }
    }

    /// The per-turn agent briefing is a coherent graph snapshot: summary, known vocabulary, and
    /// every currently visible degree-zero node. Supplying names automatically closes the old gap
    /// where an agent could mutate the graph after seeing only counts and five recent entities.
    public func briefing() async throws -> String {
        try await writer.read { db in
            let connectivity = try Self.connectivitySummary(db)
            return try Self.digest(db).renderBriefing(
                typeIndex: Self.typeIndex(db), unlinkedEntityCount: connectivity.count,
                unlinkedEntities: connectivity.names)
        }
    }

    private static func digest(_ db: Database) throws -> KnowledgeDigest {
        let entities = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM entity") ?? 0
        let relations = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM relation") ?? 0
        let observations = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM observation") ?? 0
        let typeCounts = try Row.fetchAll(
            db,
            sql: """
                SELECT type, COUNT(*) AS n FROM entity GROUP BY type
                ORDER BY n DESC, type COLLATE NOCASE ASC
                """
        ).map { KnowledgeTypeCount(type: $0["type"], count: $0["n"]) }
        let recent = try Row.fetchAll(
            db,
            sql: """
                SELECT name, type, updated_at FROM entity
                ORDER BY updated_at DESC, name COLLATE NOCASE ASC LIMIT ?
                """,
            arguments: [digestRecentLimit]
        ).map {
            KnowledgeRecentEntity(name: $0["name"], type: $0["type"], updatedAt: $0["updated_at"])
        }
        return KnowledgeDigest(
            entityCount: entities, relationCount: relations, observationCount: observations,
            typeCounts: typeCounts, recentlyUpdated: recent)
    }

    private static func typeIndex(_ db: Database) throws -> [KnowledgeTypeIndexEntry] {
        var order: [String] = []
        var namesByType: [String: [String]] = [:]
        for row in try Row.fetchAll(
            db, sql: "SELECT type, name FROM entity ORDER BY type COLLATE NOCASE, name COLLATE NOCASE"
        ) {
            let type: String = row["type"], name: String = row["name"]
            if namesByType[type] == nil { order.append(type); namesByType[type] = [] }
            if namesByType[type]!.count < typeIndexNamesPerType { namesByType[type]!.append(name) }
        }
        return order.map { KnowledgeTypeIndexEntry(type: $0, names: namesByType[$0] ?? []) }
    }

    /// Degree-zero entities are the graph's actionable connectivity debt. `count` is uncapped;
    /// `names` is the recently-touched slice most likely to include a node the current turn made.
    private static func connectivitySummary(_ db: Database) throws -> (count: Int, names: [String]) {
        let predicate = """
            NOT EXISTS (
              SELECT 1 FROM relation r
              WHERE r.from_entity_id = e.id OR r.to_entity_id = e.id
            )
            """
        let count = try Int.fetchOne(
            db, sql: "SELECT COUNT(*) FROM entity e WHERE \(predicate)") ?? 0
        let names = try String.fetchAll(
            db,
            sql: """
                SELECT e.name FROM entity e WHERE \(predicate)
                ORDER BY e.updated_at DESC, e.name COLLATE NOCASE ASC LIMIT ?
                """,
            arguments: [unlinkedEntityReportLimit])
        return (count, names)
    }

    // MARK: - Whole-graph reads (the viewer window)

    /// Every entity and the relations between them, for a view that draws the graph rather than
    /// answering a question about it (`KnowledgeGraphSnapshot.swift` explains why this is not
    /// `search`). One read transaction, so the counts in the header can never disagree with the
    /// rows under them.
    ///
    /// `limit` bounds the entities loaded, most recently updated first — the cut falls on the part
    /// of the graph a reviewer is least likely to be looking for, and
    /// ``KnowledgeGraphSnapshot/isTruncated`` tells the window to say so. Edges whose other end was
    /// cut are dropped with it, so `edges` never dangles.
    public func graphSnapshot(limit: Int = KnowledgeGraphSnapshot.defaultLimit)
        async throws -> KnowledgeGraphSnapshot
    {
        let cap = max(0, limit)
        return try await writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT e.id AS id, e.name AS name, e.type AS type,
                           e.created_at AS created_at, e.updated_at AS updated_at,
                      (SELECT COUNT(*) FROM observation o WHERE o.entity_id = e.id) AS observations,
                      (SELECT COUNT(*) FROM anchor a WHERE a.entity_id = e.id) AS anchors,
                      (SELECT COUNT(*) FROM relation r
                         WHERE r.from_entity_id = e.id OR r.to_entity_id = e.id) AS relations
                    FROM entity e
                    ORDER BY e.updated_at DESC, e.name_key ASC
                    LIMIT ?
                    """,
                arguments: [cap])
            let ids: [Int64] = rows.map { $0["id"] }
            let nodes = rows.map {
                KnowledgeGraphSnapshot.Node(
                    name: $0["name"], type: $0["type"], createdAt: $0["created_at"],
                    updatedAt: $0["updated_at"], observationCount: $0["observations"],
                    anchorCount: $0["anchors"], relationCount: $0["relations"])
            }

            var edges: [KnowledgeGraphSnapshot.Edge] = []
            if !ids.isEmpty {
                let list = Self.placeholders(ids.count)
                edges = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT f.name AS from_name, t.name AS to_name, r.type AS type,
                               r.created_at AS created_at,
                               r.created_by_session AS created_by_session
                        FROM relation r
                        JOIN entity f ON f.id = r.from_entity_id
                        JOIN entity t ON t.id = r.to_entity_id
                        WHERE r.from_entity_id IN (\(list)) AND r.to_entity_id IN (\(list))
                        ORDER BY f.name_key, t.name_key, r.type
                        """,
                    arguments: StatementArguments(ids + ids)
                ).map {
                    KnowledgeGraphSnapshot.Edge(
                        from: $0["from_name"], to: $0["to_name"], type: $0["type"],
                        createdAt: $0["created_at"], createdBySession: $0["created_by_session"])
                }
            }

            return KnowledgeGraphSnapshot(
                nodes: nodes, edges: edges,
                totalEntities: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM entity") ?? 0,
                totalRelations: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM relation") ?? 0,
                totalObservations: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM observation") ?? 0)
        }
    }

    /// One entity in full, addressed the way the agent addresses it, with the timestamps and the
    /// writing session that ``get`` does not carry. Nil when no entity has that name.
    public func entityRecord(name: String) async throws -> KnowledgeEntityRecord? {
        try await writer.read { db in
            guard let entity = try Self.entity(db, named: name) else { return nil }
            let observations = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, text, created_at, created_by_session FROM observation
                    WHERE entity_id = ? ORDER BY created_at, id
                    """,
                arguments: [entity.id]
            ).map {
                KnowledgeEntityRecord.Observation(
                    id: $0["id"], text: $0["text"], createdAt: $0["created_at"],
                    createdBySession: $0["created_by_session"])
            }

            // Same order as `get`: outgoing first, each side by neighbor name then relation type.
            var relations = try Self.relations(db, entityID: entity.id, direction: .outgoing)
            relations += try Self.relations(db, entityID: entity.id, direction: .incoming)

            return KnowledgeEntityRecord(
                name: entity.name, type: entity.type, createdAt: entity.createdAt,
                updatedAt: entity.updatedAt, observations: observations, relations: relations,
                anchors: try Self.anchors(db, entityID: entity.id))
        }
    }

    private static func relations(
        _ db: Database, entityID: Int64, direction: KnowledgeRelationDirection
    ) throws -> [KnowledgeEntityRecord.Relation] {
        // The two directions are the same query with the ends swapped; the interpolated column
        // names are these two literals and never anything a caller supplied.
        let (own, neighbor) = direction == .outgoing
            ? ("from_entity_id", "to_entity_id")
            : ("to_entity_id", "from_entity_id")
        return try Row.fetchAll(
            db,
            sql: """
                SELECT r.type AS type, e.name AS name, e.type AS neighbor_type,
                       r.created_at AS created_at, r.created_by_session AS created_by_session
                FROM relation r JOIN entity e ON e.id = r.\(neighbor)
                WHERE r.\(own) = ? ORDER BY e.name, r.type
                """,
            arguments: [entityID]
        ).map {
            KnowledgeEntityRecord.Relation(
                direction: direction, type: $0["type"], neighborName: $0["name"],
                neighborType: $0["neighbor_type"], createdAt: $0["created_at"],
                createdBySession: $0["created_by_session"])
        }
    }

    // MARK: - Provenance (internal test/diagnostic seam)

    /// The session that recorded an observation. Internal because the wire contract does not carry
    /// provenance today — it is stamped so it is *there* when a reply or an audit view wants it.
    func observationSession(id: Int64) async throws -> String? {
        try await writer.read { db in
            try String.fetchOne(
                db, sql: "SELECT created_by_session FROM observation WHERE id = ?", arguments: [id])
        }
    }

    /// The session that recorded a relation, addressed the way the agent addresses it.
    func relationSession(from: String, to: String, type: String) async throws -> String? {
        try await writer.read { db in
            try String.fetchOne(
                db,
                sql: """
                    SELECT r.created_by_session FROM relation r
                    JOIN entity f ON f.id = r.from_entity_id
                    JOIN entity t ON t.id = r.to_entity_id
                    WHERE f.name_key = ? AND t.name_key = ? AND r.type = ?
                    """,
                arguments: [Self.nameKey(from), Self.nameKey(to), type])
        }
    }

    // MARK: - Row loading

    private struct EntityRecord: Sendable {
        var id: Int64
        var name: String
        var type: String
        var createdAt: Date
        var updatedAt: Date

        init(_ row: Row) {
            id = row["id"]
            name = row["name"]
            type = row["type"]
            createdAt = row["created_at"]
            updatedAt = row["updated_at"]
        }
    }

    /// The one definition of name equality in this store: trim, case-fold, and normalize to a
    /// single Unicode composition, so `Café`, ` CAFÉ ` and a decomposed `Cafe\u{301}` are one name.
    /// The `name_key` column stores it, the unique index is on it, and every by-name lookup asks
    /// for it — `name` itself only ever carries the casing the caller wrote, for display.
    ///
    /// Search's "case-insensitive" folds through the same function, on both sides of the wall: it
    /// is what `tokens(of:)`, ``tier(entity:query:tokens:hasObservationMatch:)`` and the SQL
    /// `nucleic_fold` all use, so there is exactly one answer to "are these the same text".
    static func nameKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .precomposedStringWithCanonicalMapping
    }

    private static func entity(_ db: Database, named name: String) throws -> EntityRecord? {
        let key = nameKey(name)
        guard !key.isEmpty else { return nil }
        return try Row.fetchOne(
            db, sql: "SELECT * FROM entity WHERE name_key = ? LIMIT 1",
            arguments: [key]).map(EntityRecord.init)
    }

    private static func loadEntities(_ db: Database, ids: [Int64]) throws -> [Int64: EntityRecord] {
        guard !ids.isEmpty else { return [:] }
        let rows = try Row.fetchAll(
            db, sql: "SELECT * FROM entity WHERE id IN (\(placeholders(ids.count)))",
            arguments: StatementArguments(ids))
        return rows.reduce(into: [:]) { map, row in
            let record = EntityRecord(row)
            map[record.id] = record
        }
    }

    private static func anchors(_ db: Database, entityID: Int64) throws -> [KnowledgeAnchor] {
        try Row.fetchAll(
            db, sql: "SELECT * FROM anchor WHERE entity_id = ? ORDER BY path, id",
            arguments: [entityID]
        ).map(anchor(from:))
    }

    private static func anchor(from row: Row) -> KnowledgeAnchor {
        KnowledgeAnchor(
            id: row["id"], entityID: row["entity_id"], path: row["path"], detail: row["detail"],
            createdAt: row["created_at"])
    }

    private static func touch(_ db: Database, entityID: Int64, at stamp: Date) throws {
        try db.execute(
            sql: "UPDATE entity SET updated_at = ? WHERE id = ?", arguments: [stamp, entityID])
    }

    // MARK: - Match assembly

    /// Turns a ranked page of entity ids into search matches, in the order given. Observations lead
    /// with the ones that matched (oldest first, the order they were learned in) and are topped up
    /// with the most recent others.
    private static func buildMatches(
        _ db: Database, ids: [Int64], matched: [Int64: Set<Int64>]
    ) throws -> [KnowledgeSearchMatch] {
        guard !ids.isEmpty else { return [] }
        let entities = try loadEntities(db, ids: ids)
        let list = placeholders(ids.count)
        let arguments = StatementArguments(ids)

        var observations: [Int64: [KnowledgeObservationRef]] = [:]
        for row in try Row.fetchAll(
            db,
            sql: """
                SELECT id, entity_id, text FROM observation WHERE entity_id IN (\(list))
                ORDER BY entity_id, created_at, id
                """,
            arguments: arguments
        ) {
            let entityID: Int64 = row["entity_id"]
            observations[entityID, default: []].append(
                KnowledgeObservationRef(id: row["id"], text: row["text"]))
        }

        var anchorsByEntity: [Int64: [KnowledgeAnchor]] = [:]
        for row in try Row.fetchAll(
            db,
            sql: "SELECT * FROM anchor WHERE entity_id IN (\(list)) ORDER BY entity_id, path, id",
            arguments: arguments
        ) {
            let entityID: Int64 = row["entity_id"]
            anchorsByEntity[entityID, default: []].append(anchor(from: row))
        }

        // Both directions in one pass; a self-relation legitimately counts at each end.
        var relationCounts: [Int64: Int] = [:]
        for row in try Row.fetchAll(
            db,
            sql: """
                SELECT id, SUM(n) AS n FROM (
                  SELECT from_entity_id AS id, COUNT(*) AS n FROM relation
                    WHERE from_entity_id IN (\(list)) GROUP BY from_entity_id
                  UNION ALL
                  SELECT to_entity_id AS id, COUNT(*) AS n FROM relation
                    WHERE to_entity_id IN (\(list)) GROUP BY to_entity_id
                ) GROUP BY id
                """,
            arguments: StatementArguments(ids + ids)
        ) {
            relationCounts[row["id"]] = row["n"]
        }

        return ids.compactMap { id in
            guard let entity = entities[id] else { return nil }
            let all = observations[id] ?? []
            let hits = matched[id] ?? []
            let leading = all.filter { hits.contains($0.id) }
            let rest = all.filter { !hits.contains($0.id) }.reversed()
            return KnowledgeSearchMatch(
                name: entity.name, type: entity.type, updatedAt: entity.updatedAt,
                observations: Array((leading + rest).prefix(KnowledgeSearchMatch.observationLimit)),
                observationCount: all.count, relationCount: relationCounts[id] ?? 0,
                anchors: anchorsByEntity[id] ?? [])
        }
    }

    // MARK: - Candidate selection

    /// Entities whose name or type contains any query token — plus, when the index exists, whatever
    /// else FTS5 thought was close. The LIKE scan is authoritative (it folds through
    /// ``nameKey(_:)``, so it is complete with respect to the contract) and the FTS pass only
    /// *widens* the candidate set; the widening is undone by
    /// ``tier(entity:query:tokens:hasObservationMatch:)``, which drops every candidate that does
    /// not satisfy the contract in Swift. So the returned matches do not depend on whether the
    /// FTS5 module was available.
    private static func matchingEntityIDs(
        _ db: Database, tokens: [String], fts: Bool
    ) throws -> Set<Int64> {
        var ids = Set<Int64>()
        let (clause, arguments) = likeClause(
            columns: ["name", "type"], tokens: tokens)
        ids.formUnion(try Int64.fetchAll(
            db, sql: "SELECT id FROM entity WHERE \(clause)", arguments: arguments))
        if fts, let match = ftsQuery(tokens) {
            ids.formUnion((try? Int64.fetchAll(
                db, sql: "SELECT rowid FROM entity_fts WHERE entity_fts MATCH ?",
                arguments: [match])) ?? [])
        }
        return ids
    }

    /// Observation id → owning entity id, for observations whose text contains any query token.
    ///
    /// The FTS pass is a candidate generator only, exactly as it is on the entity side: its hits
    /// carry their text back so each one is re-checked against the contract in Swift before it can
    /// earn its entity a tier-4 match or lead a reply's observations. Without that check an
    /// index-widened hit (unicode61 folds diacritics, so `cafe` finds `café au lait`) would survive
    /// into the reply and the answer would depend on which SQLite build was underneath.
    private static func matchingObservations(
        _ db: Database, tokens: [String], fts: Bool
    ) throws -> [Int64: Int64] {
        var hits: [Int64: Int64] = [:]
        let (clause, arguments) = likeClause(columns: ["text"], tokens: tokens)
        for row in try Row.fetchAll(
            db, sql: "SELECT id, entity_id FROM observation WHERE \(clause)", arguments: arguments
        ) {
            hits[row["id"]] = row["entity_id"]
        }
        if fts, let match = ftsQuery(tokens) {
            let rows = (try? Row.fetchAll(
                db,
                sql: """
                    SELECT o.id AS id, o.entity_id AS entity_id, o.text AS text
                    FROM observation_fts f
                    JOIN observation o ON o.id = f.rowid WHERE f.observation_fts MATCH ?
                    """,
                arguments: [match])) ?? []
            for row in rows where matches(text: row["text"], tokens: tokens) {
                hits[row["id"]] = row["entity_id"]
            }
        }
        return hits
    }

    /// The contract itself: does this text contain any query token, folded the one way text is
    /// folded? The SQL scan's `nucleic_fold(col) LIKE '%token%'` is this predicate in SQLite.
    private static func matches(text: String, tokens: [String]) -> Bool {
        let folded = nameKey(text)
        return tokens.contains { folded.contains($0) }
    }

    /// The subset of `ids` passing the type and path filters. Type is an exact case-insensitive
    /// match (it is a classifier, not free text); path is containment, so `Sources/NucleicCore`
    /// selects everything anchored under it.
    private static func applyFilters(
        _ db: Database, ids: [Int64], entityType: String?, path: String?
    ) throws -> Set<Int64> {
        guard !ids.isEmpty else { return [] }
        guard entityType != nil || path != nil else { return Set(ids) }
        var sql = "SELECT id FROM entity WHERE id IN (\(placeholders(ids.count)))"
        var arguments: [(any DatabaseValueConvertible)?] = ids.map { $0 }
        if let entityType {
            sql += " AND type = ? COLLATE NOCASE"
            arguments.append(entityType)
        }
        if let path {
            sql += """
                 AND EXISTS (SELECT 1 FROM anchor a WHERE a.entity_id = entity.id
                   AND lower(a.path) LIKE ? ESCAPE '\\')
                """
            arguments.append("%" + escapedLike(path.lowercased()) + "%")
        }
        return Set(try Int64.fetchAll(db, sql: sql, arguments: StatementArguments(arguments)))
    }

    /// Filter-only listing (overview mode with a type or path filter): no query to rank by, so the
    /// order is most-recently-updated first.
    private static func filteredEntityIDs(
        _ db: Database, entityType: String?, path: String?, limit: Int
    ) throws -> [Int64] {
        var sql = "SELECT id FROM entity WHERE 1 = 1"
        var arguments: [(any DatabaseValueConvertible)?] = []
        if let entityType {
            sql += " AND type = ? COLLATE NOCASE"
            arguments.append(entityType)
        }
        if let path {
            sql += """
                 AND EXISTS (SELECT 1 FROM anchor a WHERE a.entity_id = entity.id
                   AND lower(a.path) LIKE ? ESCAPE '\\')
                """
            arguments.append("%" + escapedLike(path.lowercased()) + "%")
        }
        sql += " ORDER BY updated_at DESC, name COLLATE NOCASE ASC LIMIT ?"
        arguments.append(limit)
        return try Int64.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))
    }

    // MARK: - Query plumbing

    /// Whitespace-separated, folded, non-empty query tokens — the unit matching is defined in.
    /// Folded through ``nameKey(_:)`` so a token compares identically in Swift and in SQL.
    private static func tokens(of query: String) -> [String] {
        query.components(separatedBy: .whitespacesAndNewlines)
            .map(nameKey)
            .filter { !$0.isEmpty }
    }

    /// `(nucleic_fold(col) LIKE ? ESCAPE '\' OR …)` across every column × token, with its
    /// arguments. `nucleic_fold` is ``nameKey(_:)`` exposed to SQLite rather than the built-in
    /// `lower()`, which folds ASCII only: with `lower()` the scan would miss `CAFÉ` that the
    /// Swift-side check then accepted, and the FTS pass would be the only thing that found it —
    /// which is precisely the divergence between builds this contract rules out.
    private static func likeClause(
        columns: [String], tokens: [String]
    ) -> (String, StatementArguments) {
        var terms: [String] = []
        var arguments: [(any DatabaseValueConvertible)?] = []
        for token in tokens {
            for column in columns {
                terms.append("nucleic_fold(\(column)) LIKE ? ESCAPE '\\'")
                arguments.append("%" + escapedLike(token) + "%")
            }
        }
        guard !terms.isEmpty else { return ("0", StatementArguments()) }
        return ("(" + terms.joined(separator: " OR ") + ")", StatementArguments(arguments))
    }

    private static func escapedLike(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    /// `"tok"* OR "tok2"*` — an FTS5 prefix query over the tokens. Quotes are doubled so no token
    /// can escape into FTS5's query syntax; a token that reduces to nothing is dropped.
    private static func ftsQuery(_ tokens: [String]) -> String? {
        let terms = tokens
            .map { $0.replacingOccurrences(of: "\"", with: "\"\"") }
            .filter { !$0.isEmpty }
            .map { "\"\($0)\"*" }
        return terms.isEmpty ? nil : terms.joined(separator: " OR ")
    }

    private static func placeholders(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ",")
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else { return nil }
        return trimmed
    }
}
