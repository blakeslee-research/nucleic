# Nucleic — Project Knowledge Graph (shared, durable context for agent sessions)

> **Status: shipped end to end.** The store and its contract are in
> [`Sources/NucleicCore/Knowledge/`](../Sources/NucleicCore/Knowledge) — `KnowledgeTypes.swift`
> (domain model, request/reply wire shapes, the digest), `KnowledgeStore.swift` (the GRDB actor,
> the `v1-knowledge` migration, search and edit semantics), `KnowledgeStoreManager.swift` (one
> store per project) — and the four MCP tools are advertised and routed by
> [`MCPApprovalServer.swift`](../Sources/NucleicCore/Claude/MCPApprovalServer.swift). The app-side
> wiring is in place too: `AppStore.knowledgeWiring(for:in:)` builds the handler bundle and the
> digest provider for every project-backed session and is called on both paths a controller comes
> into being — `createSession` and `reconstructController` (relaunch) — so a chat keeps its graph
> across restarts; the controller puts the bundle on `RunSpec.knowledge` / `ResumeSpec.knowledge`
> every turn, and `SessionController.appendedSystemPrompt(knowledgeBriefing:)` composes the digest
> into the environment briefing. This doc cites those files by name and not by line. When a doc
> and the code disagree, the code wins.

Every Nucleic project gets a **knowledge graph**: a small, typed, per-project store of durable
facts about how that project works, written by agent sessions and read back by the sessions that
come after them. It is reached only through four MCP tools — `nucleic_knowledge_search`,
`nucleic_knowledge_get`, `nucleic_knowledge_add`, `nucleic_knowledge_edit` — and it lives in its
own SQLite file next to the project's other app-owned data, never in the repo.

The graph can also be mirrored into an Obsidian vault as linked Markdown notes; see
[Obsidian integration](OBSIDIAN.md) and the [user-facing guide](OBSIDIAN_INTEGRATION.md).

---

## 1. Thesis — programmatic shared context

A fleet of parallel agents rediscovers the same things over and over. Every session that needs to
know where the merge queue lives, why locks moved into Hydrangea, or which file owns the vsock
bridge pays for that answer again with a repo-wide grep and a chain of file reads — and then
throws the answer away when its transcript ends. `CLAUDE.md` is the usual patch for this, but a
committed markdown file is a single blob every session reads in full, it merges badly when
several worktrees edit it at once, and nothing about it is queryable.

The knowledge graph is the programmatic version of that shared context:

1. **Query before you dig.** The `search` tool's description is explicit that it is the *first*
   move, ahead of repo-wide grep/glob, whenever a session needs to know how something works,
   where a component lives, why a decision went the way it did, or what gotcha bit the last run.
   A hit costs one tool call and replaces a long walk through the tree.
2. **Fall back, then add — the doctrine.** A miss is not a dead end and is deliberately not
   framed as one. The tool description tells the agent to fall back to ordinary search of the
   code **and then write back what it learned** with `add`, so the next session does not repeat
   the dig. Every miss is supposed to convert into a hit for somebody else.
3. **Curate rather than accumulate.** `edit` exists so a session that finds a recorded fact has
   gone stale *fixes* it instead of appending a contradiction. A graph of mutually contradictory
   claims is worse than no graph, because the next reader cannot tell which claim won.

The doctrine lives in the tool descriptions, not in this doc: the descriptions are what the model
actually reads (`MCPApprovalServer.swift`, the `tools/list` block for the knowledge quartet). This
doc is the spec behind them.

---

## 2. Data model

Four kinds of row, deliberately small. Everything is addressed from the agent's side by **name**;
ids are an implementation detail the store hands back so a specific observation can be corrected
later. See `KnowledgeTypes.swift`.

| Part | What it is | Uniqueness |
| --- | --- | --- |
| **Entity** | A named, typed node — `MergeQueue` of type `component`. `type` is a free-form lowercase classifier the agent chooses (`feature`, `component`, `decision`, `convention`, `person`, …), not a closed enum, so the vocabulary grows with the project. | `name` per project, folded by `nameKey` — trimmed, case-folded, Unicode-precomposed (§3.3) |
| **Observation** | One **atomic** fact attached to an entity, stamped with the session that recorded it. Atomicity is the point: a later edit retracts exactly one claim. | exact text per entity (duplicate adds are skipped) |
| **Relation** | A typed **directed** edge; the type reads as the verb from `from` to `to` — `MergeQueue` —`serializes`→ `WorktreeMerge`. | `(from, to, type)` |
| **Anchor** | A repo-relative file path plus an optional `detail` (a symbol, a section) tying an entity to code, so "what do we already know about this file?" is a query. | `(entity, path)` |

### 2.1 `feature` — a living design and implementation record

`feature` is the canonical type for work whose useful state spans sessions. It lets the graph take
over the job normally performed by repeatedly reopening a feature, design, or plan document. A
feature entity should carry separate atomic observations for the durable parts of that state:

- its description, desired outcome, and explicit non-goals;
- approved design choices, invariants, and constraints;
- ordered implementation milestones and their acceptance criteria;
- current implementation progress, remaining work, and genuine blockers or open decisions.

The distinction from forbidden transient task state is scope and lifetime. A scratch checklist or
"fixed one test" note dies with the turn and does not belong in the graph. A milestone completing,
the next durable phase becoming actionable, or a blocker changing is shared feature state and does.
When that state changes, the agent uses `update_observation` or `delete_observation` on the old fact;
it does not append a chronological progress journal that forces the next session to reconcile stale
entries. Feature observations remain ordinary observations rather than a second schema: each has a
stable id, participates in full-text search, carries provenance, and can be corrected independently.

Implementation components point to the feature with `implements` relations (for example,
`HydrangeaNode` —`implements`→ `HydrangeaSDKPlan`). The feature should be anchored to its
originating design document when one exists and to the primary implementation surfaces as they
land. The graph then becomes the current state; the document remains useful as historical depth,
not mandatory startup reading.

**Provenance.** `observation.created_by_session` and `relation.created_by_session` record the
session id that wrote the row (`nil` for rows written outside a session — import, migration,
seeding). It is stamped so it is *there* when a reply or an audit view wants it; today's wire
contract does not carry it, and the store exposes it only through the internal
`observationSession(id:)` / `relationSession(from:to:type:)` seam.

**Timestamps.** `created_at` and `updated_at` on each entity; `updated_at` is bumped whenever an
observation, relation, or anchor of that entity changes. That column is what "recently updated" in
the digest and the tie-breaker in search ordering key off. Timestamps cross the wire as ISO-8601
internet date-time strings without fractional seconds — the graph's resolution is "when did we
learn this", not milliseconds (`KnowledgeWire`).

**Determinism.** Every reply is emitted through `JSONValue.canonicalString()`, so keys are sorted
and the bytes are reproducible; the wire shapes documented above each reply type in
`KnowledgeTypes.swift` are pinned by the server tests.

---

## 3. Storage

### 3.1 One SQLite file per project

```
<data root>/projects/<ProjectID>/knowledge.sqlite
```

— i.e. `~/Library/Application Support/Nucleic/projects/<ProjectID>/knowledge.sqlite` on macOS,
derived through `NucleicPaths.projectDataDirectory(for:)` so an install that relocates its data
root (`NUCLEIC_DATA_DIR`, the Windows branch) relocates the graphs with it.
`KnowledgeStoreManager` (a process-wide actor, `KnowledgeStoreManager.shared`) owns exactly one
`KnowledgeStore` per `ProjectID` and hands the same instance to every caller, so the
one-file-per-project rule does not turn into a pile of duplicate connections. Deleting a project
calls `removeStore(for:)`, which drops the handle and removes the project's data directory
best-effort — a knowledge file that refuses to unlink must not abort a project deletion.

Access is a GRDB `DatabasePool` in **WAL** mode with `PRAGMA foreign_keys = ON`, wrapped in a
Swift actor. WAL means a reader never blocks the writer, and the actor means the four tools can
hammer the store from any number of concurrent runs without a lock discipline of their own. Tests
use `KnowledgeStore.inMemory()` (a `DatabaseQueue`), and `KnowledgeStoreManager.setRootDirectory(_:)`
redirects every project directory so a test never touches the real Application Support tree.

### 3.2 Why a per-project file — and not the alternatives

- **Not the shared `nucleic.sqlite` metadata store.** A project's graph is its own artifact with
  its own lifetime: it should be deletable with the project, copyable with the project, and
  inspectable on its own. Putting it in the global store would mean every project's facts share
  one migration timeline, one file lock, and one blast radius, for no gain — nothing ever queries
  across projects.
- **Not files committed to the repo.** This is the important one. Nucleic's whole shape is *many
  worktrees of the same repo, live at once*. A repo-committed knowledge file would be invisible
  to a sibling worktree until somebody merged it, and two agents recording what they learned in
  the same file at the same time is a merge conflict by construction — exactly the failure mode
  that makes `CLAUDE.md` unpleasant in a fleet. A single app-owned file *outside* every worktree
  gives instant sharing across concurrent sessions and worktrees (they all open the same store
  through the same actor), zero merge conflicts (SQLite rows, not text hunks), and no repo churn
  — the graph never shows up in a diff, a review, or a commit the user did not intend.
- The cost is that the graph is **machine-local** (§10).

### 3.3 Schema

The `v1-knowledge` migration in `KnowledgeStore.swift` creates four ordinary tables — `entity`,
`observation`, `relation`, `anchor` — with:

- `INTEGER PRIMARY KEY AUTOINCREMENT` everywhere. Observation ids are handed to the agent and used
  to edit rows later; a reused rowid would silently retarget a stale id at a different fact.
- A **unique** index on a stored `entity(name_key)` column. Names are the agent's handle and it
  will not remember the casing it used last week, so uniqueness is case-insensitive and enforced
  by the index rather than by a read-then-write race in Swift. The key is `nameKey(name)` — trim,
  case-fold, precompose — written by Swift on every insert, *not* `name COLLATE NOCASE`: NOCASE
  folds ASCII only, so it would let `Café` and `CAFÉ` become two entities. Folding in Swift also
  keeps one authority for "are these the same text": the same function backs by-name lookup, the
  `get` suggestions, and search's case-insensitivity (as the SQL `nucleic_fold`). `name` itself
  stores whatever casing the caller wrote, for display.
- `ON DELETE CASCADE` from `observation`, `relation` (both ends), and `anchor` to `entity`, which
  is what makes `delete_entity` take everything hanging off the entity with it.
- Supporting indexes on `entity(type)`, `entity(updated_at)`, `observation(entity_id, id)`,
  `relation(to_entity_id)`, and `anchor(path)`, plus the `(from, to, type)` and `(entity, path)`
  unique constraints that make re-adding a relation or an anchor a no-op instead of an error.

### 3.4 FTS5, with LIKE as the contract

An FTS5 external-content index (`entity_fts`, `observation_fts`) is created with triggers that
keep it in step with the base tables. Two decisions matter:

1. **The substring contract is authoritative; FTS is only a recall accelerator.** Matching is
   *defined* as case-insensitive substring containment of any whitespace-separated query token in
   an entity's name, its type, or one of its observations' text — where "case-insensitive" is
   `KnowledgeStore.nameKey(_:)`, the store's one folding authority, exposed to SQL as the
   `nucleic_fold` function so the scan folds its columns exactly the way Swift does. FTS5's
   tokenizer only *approximates* that predicate in both directions: it finds whole words and word
   prefixes (so it misses mid-word substrings the scan catches), and its unicode61 tokenizer folds
   diacritics away (so it would otherwise let `cafe` match `café au lait`). The scan therefore
   guarantees completeness, and every candidate the index adds is **re-verified in Swift against
   the same predicate** before it can reach a reply — observation hits by an explicit check,
   entity hits by the ranking's own tier test, which drops a candidate that satisfies no tier.
   Search returns **identical** results with or without FTS5.
2. **Index creation is not a migration.** A SQLite build without the FTS5 module would fail a
   migration and leave the whole store unopenable, when the correct answer is to run without the
   index. `configureFullTextIndex` catches that, leaves `ftsEnabled` false, and the public API
   behaves identically. A store first opened without FTS5 picks the index up — and rebuilds it
   from the existing rows — the next time it is opened on a build that has it. The triggers are
   created from the start because retrofitting them onto a populated table is the expensive case.

---

## 4. Read semantics

### 4.1 Search

`search` has two modes, chosen by the query:

- **Query mode.** Candidates are entities whose name or type contains a token, plus entities
  owning an observation that does. `entity_type` filters on an exact case-insensitive type (it is
  a classifier, not free text); `path` filters on containment against the entity's anchors, so
  `Sources/NucleicCore` selects everything anchored under it. `limit` defaults to 20 and is
  **clamped** to 1–100 rather than refused, so a model that asks for 5000 gets a usable page.
- **Overview mode** (`query` absent or blank). The answer is the *shape* of the graph rather than
  a page of it: the digest (§8) plus a type index listing entity names by type (capped at 25 names
  per type). This is how a session orients itself before it knows what to ask for. Filters still
  narrow — "everything of type `decision`" is a legitimate browse — and with nothing to rank by,
  the listing is most-recently-updated first.

**Ranking tiers.** A candidate places in the first tier it satisfies; ties break on
`updated_at` descending, then name, then id. Name hits beat type hits beat observation hits,
because the agent searched for a *thing* and the thing's own name is the strongest evidence it
found it:

| Tier | Condition |
| --- | --- |
| 0 | the entity name equals the whole query |
| 1 | every query token appears in the name |
| 2 | some query token appears in the name |
| 3 | some query token appears in the type |
| 4 | an observation matched |

Each match is a summary, not the entity: name, type, `updated_at`, up to 5 observations (leading
with the ones that matched, so the text that earned the hit is visible), the total observation
count so a truncated list is visibly truncated, a relation *count* (edges are enumerated by `get`,
not here), and the anchors. `total_entity_count` reports the whole graph, so a truncated page is
visibly a page.

### 4.2 Get

`get` takes names and returns entities in full, in request order: every observation with the `id`
needed to correct it later, every relation at either end with the neighbor's name, type and
direction (so the agent can walk the graph by name in a follow-up call), and every anchor with its
detail — the anchors are where the agent should start reading code.

A miss is **not** an error. It returns `found:false` with `suggestions`: the nearest existing
names, ranked by containment first (the agent typed a fragment or a longer phrase) and then by
Levenshtein distance within a tolerance of `max(2, typed.count / 3)`, capped at 5. Deliberately
crude and entirely deterministic — it is a "did you mean", not a second search — and it exists so
a near miss gets retried with the right spelling instead of being read as "nothing is recorded".

---

## 5. Write semantics

### 5.1 Add is additive and idempotent

`add` applies entities before relations, so a relation may name an entity created earlier in the
same call. Within that:

- An entity that already exists is **extended, never overwritten**, and `type` is applied *only*
  at creation. Reclassifying is `edit`'s job (`set_entity_type`), so a careless add cannot
  reclassify a graph somebody spent a week curating.
- Exact-duplicate observations are skipped, and duplicate `(from, to, type)` relations and
  `(entity, path)` anchors are no-ops. Duplicate suppression is case-*sensitive* on the trimmed
  text: "Uses WAL." and "uses wal." are different claims, and collapsing them would silently drop
  one. Re-running the same add is still a visible no-op.
- A relation endpoint that does not exist is **auto-created** (untyped) rather than refused — an
  edge is worth recording even when its ends are not described yet — and reported back separately
  so the agent knows a bare node now exists that it may want to flesh out.
- The reply's three name lists (`created_entities`, `existing_entities`, `auto_created_entities`)
  are disjoint by contract and together account for every entity the call touched, and the
  `skipped_*` counts make an idempotent re-run legible rather than a silent doubling.

### 5.2 Edit is per-operation

`edit` carries an ordered batch of nine operation kinds: `rename_entity`, `set_entity_type`,
`merge_entities`, `delete_entity`, `update_observation`, `delete_observation`, `delete_relation`,
`add_anchor`, `remove_anchor`.

- Operations are applied **in order**, each in **its own transaction**, and each is reported
  independently. One stale id must not lose a batch of unrelated corrections, so a failure rolls
  back only its own partial work and the following operations still run. `ok:true` means the batch
  *ran* — the caller has to read `failed_count` and the per-operation entries.
- `update_observation` rewrites the text in place, keeping the id and the provenance. That is the
  whole reason it exists next to delete-then-add.
- `delete_entity` **cascades** — observations, anchors, and every relation at either end — so
  renaming or reclassifying is preferred when the thing still exists under another guise.
- A pure re-casing (`mergequeue` → `MergeQueue`) is the same row, not a name collision.
- `merge_entities {source, into}` is the answer to the *other* failure of a rename: not "this thing
  changed name" but "this thing got recorded twice". `rename_entity` onto an existing name is
  refused precisely because it would have to discard one of the two, so merge folds `source` into
  `into` and deletes it. The survivor keeps its own name, type and creation date; observations,
  anchors and relations **move** rather than being copied, so an observation keeps its id and the
  session that first wrote it and a merge launders no provenance. What the survivor already has is
  dropped rather than doubled — a verbatim-duplicate observation, an anchor on the same path, an
  identical relation — as are the edges that ran *between* the two, which the merge has just made
  vacuous. An untyped survivor adopts the source's type; a typed one keeps its own. Every neighbor
  of a moved edge is touched, so recency stays honest on both sides of the change.

---

## 6. The MCP tools

Four tools, one capability. All four are advertised from a **single registration** —
`MCPApprovalServer.registerKnowledge(token:handlers:)` taking one `KnowledgeToolHandlers` bundle
(the closest precedent is `registerMeshMessaging`, which likewise serves several tool names from
one bundle). A session either has the graph or has none of it: a session that may read it may also
write it, and a session with no graph sees no knowledge tools in `tools/list` at all.

| Tool | Arguments | Notes |
| --- | --- | --- |
| `nucleic_knowledge_search` | `query?`, `entity_type?`, `path?`, `limit?` (1–100, default 20) | All optional. Blank/absent `query` ⇒ overview. `readOnlyHint`, so the CLI may run it concurrently with sibling calls — "search first" is meant to cost nothing. |
| `nucleic_knowledge_get` | `names` (array of strings, required) | `readOnlyHint`. Entries return in request order; misses carry `suggestions`. |
| `nucleic_knowledge_add` | `entities[]` — `{name, type?, observations[]?, anchors[]?}` where an anchor is `{path, detail?}` — and `relations[]` — `{from, to, type}` | An entity with no usable `name`, a blank observation, or a relation missing a field is dropped. The reply includes the post-write `unlinked_entities` connectivity review. |
| `nucleic_knowledge_edit` | `operations[]`, each discriminated by `op` | `rename_entity {name, new_name}`, `set_entity_type {name, type}`, `merge_entities {source, into}`, `delete_entity {name}`, `update_observation {id, text}`, `delete_observation {id}`, `delete_relation {from, to, type}`, `add_anchor {entity, path, detail?}`, `remove_anchor {entity, path}`. The reply identifies degree-zero nodes an edit left behind. |

Replies are one of three shapes, always serialized through `wireJSON()`: the success payload
(`{"ok":true, …}`), `{"denied":true,"message":…}` when the call was refused, or
`{"failed":true,"message":…}` when it was allowed but the store could not complete it. None of the
handler closures throw — an agent always gets a readable tool result rather than a transport error.

**Connectivity is made visible at both mutation seams.** Successful `add` and `edit` replies carry
`unlinked_entity_count` plus a recently-touched, 50-name-capped `unlinked_entities` list. This is a
warning rather than a hard constraint: the graph's first node and genuinely independent concepts
are valid, but a newly-created name appearing in the list demands an explicit relation review. The
`add` description tells the agent to inspect the briefing/overview, reuse exact existing names, and
put relations in the same call; the `edit` description calls out the neighbors that a relation or
entity deletion can disconnect.

**Lenient-drop, then deny if nothing survives.** `edit` drops an operation with an unknown `op` or
a missing required field, so its siblings still run. A batch in which *nothing* parsed would
otherwise reach the store as an empty request and come back `{"ok":true,"applied_count":0}` — a
success the agent would believe — so the server denies it with a message that says why. The tool
description promises exactly this behavior.

**In the UI**, the quartet renders through `SandboxToolDisplay` as "project knowledge" rather than
"knowledge graph" (the graph is the implementation detail; what the user cares about is that it is
*this project's*), collapses under one `knowledge` group so a search→read→write run reads as one
piece of work, and shows the query, the requested names, or a summary of what is being written as
the row's detail.

---

## 7. Gating posture

The knowledge tools are **pre-allowed** — the qualified tool names go into the CLI's
`--allowedTools` when the run has knowledge handlers, exactly as `nucleic_monitor`, the mesh
messaging tools, and the VM lifecycle tools are. Calls therefore reach our handler directly
instead of taking the provider's permission path, and **the handler is the sole gate**: with no
`KnowledgeToolHandlers` registered for the token, every knowledge call returns
`.denied("Project knowledge tools are not enabled in this session.")` rather than reaching a
store.

That is safe because of what the store *is*. It is app-owned data in Nucleic's own Application
Support tree — not the repo, not the host filesystem, not the network. A knowledge call cannot
write a file the user would review, cannot execute anything, cannot leave the machine, and cannot
touch another project's graph (the manager keys stores by `ProjectID`). The worst a confused agent
can do is record a wrong fact — which the next session corrects with `edit`, which is why `edit`
is in the pre-allowed set alongside the reads. Putting an approval prompt in front of "the agent
wants to remember something" would train users to click through prompts for no safety in return.

---

## 8. The environment briefing digest

A store nobody is told about is a store nobody writes to. So the session's environment briefing —
the guidance appended to a run's system prompt each turn, assembled in `SessionController`
alongside the sandbox build guidance and the nvrsion version-control guidance — carries a bounded
plain-text context snapshot of the project's graph, produced by `KnowledgeStore.briefing()` from
one read transaction.

The digest itself (`KnowledgeStore.digest()`) is entity/observation/relation totals, the type
histogram (descending by count), and the most-recently-updated entities. The briefing augments that
with the exact existing entity names grouped by type (80 names globally, while the underlying type
index remains capped at 25 names per type) and the current degree-zero entity list (50 names, plus
the uncapped count). This means an agent sees the graph's vocabulary before its first mutation of a
turn instead of seeing only counts and five recent names. When either bound truncates, the text
directs the agent to `nucleic_knowledge_search` overview mode for the larger index.

The standing instruction is correspondingly concrete: look up likely neighbors before inventing a
name, reuse their exact handles, and — except for the first node or a genuinely independent concept
— include at least one typed relation in the same add call. It is guidance rather than a database
invariant because a disconnected concept can be honest knowledge; the mutation reply makes that
choice visible and repairable instead of silently accumulating an island.

**The digest is read on the first turn of every project-backed session, which materializes the
project's knowledge file even if no tool is ever called.** That is deliberate, not an oversight:
the briefing's whole job is to tell a session the graph is there, and the case that most needs
telling is the empty one — so the provider has to open (and therefore create and migrate) the
store to report "empty" rather than skip the paragraph. The cost is a few KB of SQLite per
project, once.

**An empty graph is a first-class case, not an omission.** `renderBriefing()` still emits a line
saying the graph exists and is empty, and tells the session to seed it as it learns the project.
The same digest and type-index producers feed `search`'s overview mode, so the briefing and the tool
agree by construction.

---

## 9. Eligibility

The graph is **per project**, so a run gets the tools exactly when it has a project to key on:

- **Project-backed sessions** — ordinary chats in any project, Control or not. `AppStore` resolves
  the session's `ProjectID`, asks `KnowledgeStoreManager` for that project's store, and puts a
  `KnowledgeToolHandlers` bundle on the `RunSpec` (`RunSpec.knowledge`), which the backend hands
  to `MCPApprovalServer.registerKnowledge`. The handlers stamp the calling session's id as the
  provenance on every row they write.
- **Orchestra workers included.** A worker is an ordinary observed session in the same project, so
  it gets the same graph its supervisor and its siblings have. Concurrent workers share one store
  through one actor, which is precisely the property §3.2 was chosen for: a fact a worker records
  is visible to its siblings immediately, with no merge and no file conflict.
- **Not ephemeral chats.** A session with no project has no graph to open, so `RunSpec.knowledge`
  is nil and the four tools are not advertised at all — the agent never sees a tool it would only
  be denied.

Nothing about the graph is gated on Control, on Hydrangea, or on a Settings toggle.

### 9.1 Every backend, not just Claude

Eligibility is decided once, per project, on the `RunSpec` — but the tools only become *reachable*
if the backend advertises Nucleic's MCP server to the CLI it spawns, and each provider takes a
different route there:

| Backend | How the server is advertised |
| --- | --- |
| `ClaudeCodeBackend` | `--mcp-config` + the qualified names in `--allowedTools` |
| `ACPBackend` (OpenCode, OpenClaw, Hermes, Cursor) | `mcpServers` in the `session/new` params |
| `CodexAppServerBackend` / `CodexExecBackend` | `CodexGateOwnership.nucleicMCPArgs(port:)` on the argv |
| `GrokBuildBackend` | `[mcp_servers.nucleic]` in the worktree's `.grok/config.toml` — `grok` has no MCP flag, so the project config file is the only per-run route (`GrokMCPConfig`) |

This is a real failure mode, not a formality: a backend that registers handlers but advertises
nothing gives the agent a briefing that tells it to record what it learned and no tool to record it
with. Grok shipped that way until 2026-08 and contributed nothing to any project's graph.
`FakeGrokContractTests.nucleicToolsAreReachableOverTheProjectMCPConfig` is the regression test —
the stub discovers the server the way the real CLI does and asserts the quartet comes back from
`tools/list`.

**Known gap:** a *host-run* Codex session (sandboxing off, so `run.container` is nil) takes the
`else` branch in both Codex backends, which starts no approval server and passes no `mcpArgs` — so
it has no knowledge tools either. Containerized Codex, which is the default, is unaffected.

The same per-backend advertisement routes also carry any user-defined MCP servers (host-bridged or
container-local) the session has configured, alongside the `nucleic` server above — a bridged user
server appears as its own `/mcp/servers/<name>` entry next to `nucleic` in Claude's `--mcp-config`
and in Codex's `-c mcp_servers.<name>.*` overrides, and as its own entry in the ACP `mcpServers`
array or Grok's `.grok/config.toml` block. See `MCP.md` for the full per-harness comparison
(injection mechanism, double-prompt avoidance, secrets, and known limitations).

---

## 10. Limitations & future work

- **Machine-local.** The graph is *not* in Hydrangea snapshots, *not* carried by session transfer,
  and *not* replicated across the Hydrangea mesh. A project worked on from two Macs has two
  independent graphs, and a dead disk takes its graph with it. This is the accepted cost of §3.2's
  choice; the natural fix is a Hydrangea stream (the file is small, content-addressable, and already
  outside every worktree) or a `KnowledgeDigest`-shaped reconciliation over the existing sync
  protocol. Neither is built.
- **No embeddings, no semantic search.** Retrieval is FTS5 prefix matching unioned into an
  authoritative case-insensitive substring scan, ranked by the five tiers in §4.1. A query that
  shares no token with what was recorded finds nothing, however close it is in meaning. Good entity
  *names* are therefore load-bearing, which is why the tool descriptions push naming discipline and
  why overview mode exists.
- **Single-writer per app, in process.** Concurrency safety comes from the `KnowledgeStore` actor
  plus WAL, and correctness assumes one Nucleic process per file. Two Nucleic apps (or a headless
  `nucleicd`) opening the same project directory concurrently is outside what the design accounts
  for; SQLite's own locking would keep the file consistent, but the per-process actor would no
  longer be serializing all writes.
- **Provenance is stored, but not on the wire.** `created_by_session` rides on every observation and
  relation, and the viewer (§12) now shows it — but it is still absent from every *tool reply*,
  because adding a field to `KnowledgeObservationRef` would move a wire contract four backends read.
  An agent still cannot ask "who claimed this?"; a person can.
- **No pruning or decay.** Nothing ages a fact out or flags a stale one. The viewer is the review
  surface this called for, so a person can now correct or retract by hand — but it is manual: no
  staleness signal, no decay, nothing that tells you *which* of 400 facts to go look at.
- **Anchors are strings.** An anchor is a repo-relative path with no rename tracking, so moving a
  file silently orphans its anchors until someone re-anchors the entity.

---

## 11. Testing

- `Tests/NucleicCoreTests/KnowledgeStoreTests.swift` — the store: migration and schema, search
  ranking and filters, overview mode, add idempotence and the disjoint name lists, per-operation
  edit outcomes and cascade, mutation connectivity reports, suggestions, the digest and its
  briefing rendering, and the
  FTS-disabled path (the LIKE scan must return the same matches either way).
- `Tests/NucleicCoreTests/MCPApprovalServerTests.swift` — the tool layer: `tools/list` advertises
  the quartet only with a registration, argument parsing including the lenient-drop and
  wholly-unreadable-batch cases, the `denied` shape with no registration, and the exact reply
  strings (canonical key order makes them pinnable).
- `Tests/NucleicCoreTests/SandboxToolDisplayTests.swift` — the titles, activity lines, grouping,
  and detail summaries for the four tools.
- `Tests/NucleicCoreTests/KnowledgeGraphSnapshotTests.swift` — the viewer's two reads (§12):
  snapshot node/edge contents and counts, `updated_at` ordering, the cap and the edges dropped with
  a cut endpoint, and `entityRecord`'s provenance — session id present for an agent write, `nil`
  for a viewer write.
- `Tests/NucleicCoreTests/KnowledgeGraphLayoutTests.swift` — the seed layout, chiefly that it is
  **deterministic**: same snapshot in, identical positions out, independent of row order. Also that
  unrelated groups land in separate patches of canvas — every pair of cluster discs is disjoint, and
  a cluster is tighter than the gap to the next one — and that entities with no relations sit outside
  them rather than in the middle.
- `Tests/NucleicCoreTests/KnowledgeGraphSimulationTests.swift` — the live layout: that it settles and
  stays settled, that a drag moves the dragged node's neighbors and a release lets it be pulled back,
  that an absurd frame time can't fling anything off the canvas, and that the cluster separation
  survives settling — no node ends up nearer another group's middle than its own.
- `Tests/NucleicAppTests/KnowledgeGraphFilterTests.swift` — the viewer's filter and sort.
- `Tests/NucleicAppTests/KnowledgeGraphLabelsTests.swift` — caption rationing: that no two accepted
  labels land within a plate of each other, that the one kept in a crowd is the most connected (with
  observations and then name breaking the tie), that the selected entity's name survives regardless,
  that a well-spread graph keeps every name, and that the same frame always labels the same nodes.

Stores under test are either in-memory (`KnowledgeStore.inMemory()`) or rooted at a temp directory
via `KnowledgeStoreManager.setRootDirectory(_:)`, so no test touches the real Application Support
tree. Both take an injectable clock, so timestamps are pinnable.

---

## 12. The viewer window

Everything above is a machine an agent operates. The **Knowledge Graph** window is the one place a
person can look at what accumulated in it — and fix it.

**Getting there.** A `Knowledge` button in the project overview header, or **⌥⌘K** / *Window →
Knowledge Graph* for the current project. One window *per project* (unlike the single Hydrangea Mesh
Viewer), keyed by `ProjectID`, so two projects' graphs can sit side by side; reopening a project's
viewer refocuses the window it already has. No entry point appears for a remote project — the graph
is machine-local (§10) — or for the ephemeral Scratch project, which has no graph at all.

Note that **opening the viewer materializes the project's `knowledge.sqlite`** if no agent has
written to it yet: `KnowledgeStoreManager.store(for:)` creates the file on first open (§3.1). The
window is a reader, but it is not a passive one.

**Two readings of the graph.** *List* is every entity ordered by recency, name, or degree, with its
observation / relation / anchor counts. *Graph* is the picture: a glass bead per entity sized by how
much of the graph reads through it, an arrow per relation, colored by type, laid out in **three
dimensions** and drawn by Metal. The chosen mode and sort persist across opens (`@AppStorage`).

### 12.1 Why a volume

The graph reading used to be a flat canvas, and at a few hundred entities it stopped working: however
carefully a plane layout spends its area, the room for keeping nodes apart grows only as the square
of the picture's size, and a project's graph outgrows it — badges piled on badges, arrows crossing for
no reason, names on top of names. A ball's room grows as the cube, and it offers the one thing a plane
cannot: the reader can *turn* it. What is in front of what then changes with the angle instead of
being decided by draw order, and the eye reads depth from how far things slide against each other —
motion parallax, the strongest depth cue a screen has. So the design goal is to make turning cheap and
constant, and to spend every other visual channel on the graph:

| Channel | Encodes | How |
| --- | --- | --- |
| Position | Structure | **Communities** as separate lobes, a component's lobes adjacent, the loose cloud beside them |
| Color | Entity type | `KnowledgeGraphStyle`, the same palette as the list and legend |
| Size | How much of the graph reads through it | Sphere radius, √-flattened, **degree first** and observation count second |
| Silhouette | One bead against the next | The glass material's Fresnel rim, which is an outline, not a garnish (§12.3) |
| Depth | Distance from the reader | Perspective, fog toward the background, and the turn itself |
| Emphasis | Focus and context | Selection and its neighbors at full strength, the rest recede |
| Direction | Which way a relation points | An arrowhead sized in pixels, and a line that brightens tail → head |
| Text | Names, on request | Rationed captions; a **group caption** per community when zoomed out; relation types only on the selection's own edges |
| Hop focus | "Only this neighborhood" | The one control that *removes* nodes — everything past N relations from the selection is dropped and the camera refits (§12.3) |

Two of those are about the same failure and are worth naming separately, because they fix it at
different scales. **Size** answers "which of these hundreds is a landmark?" — degree is weighted above
observation count because on a relation graph the thing everything points at is what you navigate by,
and a hub that is drawn the same size as a leaf is a hub the reader cannot find. **Silhouette**
answers "how many beads am I looking at?" — a cluster of similarly-tinted spheres with no boundary
between them reads as one blob, however correct the layout underneath is.

Three things a 3D graph gets wrong by default are designed against. **Occlusion**: spheres are drawn
at 55% of the room the layout reserves for them (`KnowledgeGraphScene.sphereFill`), so the ball is
about 9% solid and a sight line through the middle of a 300-entity graph meets a quarter of a sphere
on average — the relations are what the eye lands on. Drawn at their full room the ball is opaque from
outside and only its surface layer shows. **Caging**: the loose entities are gathered into one cloud
packed *beside* the connected groups rather than on a shell around them, since in a volume the flat
canvas's outer ring becomes a cage the reader has to look through. **Scale**: a small graph's spheres
are capped at the natural 34pt badge size at the pivot's depth; the layout gives five entities the
whole ball, and drawn to fill it they would be discs a quarter of the frame across.

### 12.2 Layout

Positions come from two layouts that share a unit space (origin at the center, drawable ball bounded
by radius 1) and a hard constraint: both are **RNG-free and clock-free**, because the window re-reads
the store every 2s and any nondeterminism would make the picture twitch on every poll.
`KnowledgeGraphLayout` computes the one-shot seed off the main actor — nodes seeded over a Fibonacci
sphere in type-grouped order, relaxed in three axes; `KnowledgeGraphSimulation` then runs it live at
up to 60 Hz, so nodes shove each other apart, relations pull their ends back to a readable distance,
and the reader can drag a node (in the plane through it parallel to the screen) and park it. It cools
to a stop a few seconds after anything disturbs it, and the view stops redrawing entirely once it
settles and the camera is still.

Both are organized around **clusters** — a *community within a connected component*. The seed relaxes
each cluster on its own, scales it so its mean edge length is 1, and packs the resulting balls by a
deterministic shell scan; the simulation applies gravity to a cluster's *centroid* rather than to
each of its nodes, holds each cluster inside a ball just large enough for its members (no force at
all in the interior, so density stays even instead of peaking), and keeps the balls off one another.
That is what makes a group of related entities read as a group: pull every node toward one center
instead and unrelated groups interleave into a hairball whose edges cross for no reason. Entities
nothing relates to share one **cloud** cluster (`KnowledgeGraphLayout.clusterAssignment`) that is
positioned by the same rules — pulled toward the middle as a whole, held in a ball of its own, kept
off the groups — which is most of a young graph, and the thing that would otherwise fill the middle.

A cluster used to be exactly a connected component, and that is what stopped working at scale: a
mature project's graph is *one* component, so every mechanism in the paragraph above — per-cluster
relaxation, centroid gravity, the containing ball, cluster-vs-cluster repulsion, the packer —
collapsed to a single cluster and did nothing at all. The result was the undifferentiated sphere of
several hundred nodes the viewer was reported for. `KnowledgeGraphCommunities.partition` subdivides
inside each component by **modularity** (Louvain), so the machinery has something to separate again;
one component's communities are packed as adjacent lobes rather than scattered, and the cross-lobe
springs the seed deliberately drops then pull them into contact live. Components remain the hard
boundary — a community never spans two of them. Components with `subdivideAbove` (24) members or
fewer are left whole, because splitting a nine-node component invents structure rather than revealing
it, and a community below `minimumSize` (4) is folded into whichever neighbor it shares the most
edges with, so the packer is never handed a confetti of two-node balls.

The community pass inherits the determinism rule the rest of the layout lives by, and it needs it
more than most: modularity optimization is famously order-sensitive, and the window re-polls every
2s. So local moving visits nodes in **index order**, a tie in modularity gain goes to the **lowest
community index**, parallel edges are collapsed through a *sorted* list so the weight sums are
order-independent, and the passes are bounded by a fixed count (`maxPasses` / `maxLevels`) rather than
by a convergence test on floating-point values. The ids come out renumbered in node order, the same
contract `clusterIDs` always had — including "the cloud is numbered last", which the simulation
depends on. Two runs over the same graph produce byte-identical ids, and so does a run over the same
graph with its node and edge lists shuffled.

No two spheres may overlap, and that is a positional **constraint** applied after integration, not a
force: a force can always be out-summed by gravity and springs on a big graph, and "these two nodes
do not cover each other" is the one promise the picture cannot break. It is not scaled by the cooling
schedule, and the layout does not call itself settled while any overlap remains.

### 12.3 Rendering and interaction

`KnowledgeGraphScene` owns the layout, the orbit camera (`KnowledgeGraphCamera`: pivot, distance,
yaw, pitch; pitch clamped short of the poles), the selection, hover, pins and filter, and turns each
redraw into a `KnowledgeGraphFrame` — every color already dimmed, every edge already weighted, every
label already rationed. It is plain Swift with no GPU in it, which is what makes picking, focus and
framing testable. `KnowledgeGraphRenderer` draws that frame with three instanced Metal draws: sphere
impostors (one quad per node, shaded as a bead of glass in the fragment shader), screen-space ribbons
with an arrowhead for the relations (depth interpolated in 1/w so they sit correctly among the
spheres), and screen-aligned quads for the labels over a text atlas that AppKit rasterizes
(`KnowledgeGraphLabelAtlas`), so names land in the same GPU frame as their spheres and never lag a
turning picture. Four-sample MSAA; the view draws continuously only while something moves and on
demand otherwise.

The shaders are compiled **at launch from source** rather than from a `.metal` file: SwiftPM would
compile that with the Metal toolchain, an optional Xcode download a build machine may not have, and
the app must build without it. Compilation costs tens of milliseconds the first time the window
opens. If there is no Metal device or the shaders fail, the pane says so instead of showing a blank.
It also means the MSL has no compile step of its own — a syntax error in it surfaces only when a test
or the app actually initializes the renderer, which is what `KnowledgeGraphRendererTests` is for.

**The bead.** A node is shaded as a bead of colored glass rather than a Lambert ball, and the reason
is legibility before looks. An impostor knows its own normal exactly, and for a sphere it also knows
the **chord** each view ray cuts — `2·N.z` radii — so Beer–Lambert absorption through the glass is a
single `exp()` rather than a ray march. That gives the bead the gradient a real one has: pale and
washed at the rim, deep and rich through the middle. The absorption is measured from the **mean
chord** (`4/3` radii, the average of `2·√(1 − r²)` over the disc) rather than from zero, so a bead is
darker than its color in the middle and lighter at the edge instead of darker than its color
everywhere. That is not a taste call: the type color is one of the channels in the table above, and
the palette resolves the untyped bucket to the same mid gray the list rows show, so a material that
quietly took every tint two stops down would be answering "what type is this" wrong. On top of it sit
a hemisphere sky/ground ambient keyed to `N.y` in view space (so a bead's top and bottom are told
apart at a glance instead of by one headlight term), a tight front-surface specular, a refracted
caustic — the hot spot the bead focuses on its own far wall, placed opposite the highlight and faded
by how much glass the pixel looks through — and a **Schlick–Fresnel rim**, `0.04 + 0.96·(1 − N·V)⁵`,
which on a sphere is exactly its silhouette. That rim is the point: it is the outline separating one
bead from the next where they overlap. It is mixed toward the *opposite* of the window background
rather than toward white, so it reads as an outline in light appearance as well as dark.

Everything but the transmitted body is scaled by an **emphasis** term carried in the node color's
alpha (`KnowledgeGraphFrame.Node.color.w`) — not opacity, which the pipeline has no room for. A
receded, out-of-focus bead goes matte instead of sparkling its specular back at the reader.

Two invariants the material is written around, and which anything editing it must preserve. It reads
**no texture and no framebuffer**: the interior stays opaque, `coverage` remains the only thing ever
written to alpha, and so the spheres never need depth-sorting against each other and early-Z survives.
And below a ~4 pt radius it takes a **flat branch** — the tint itself, which is what the absorption
term comes to at the mean chord, plus a touch of rim so the dot does not vanish into the background;
no caustic, no specular. A one-pixel highlight is aliasing sparkle rather than shading,
and at the zoom where a few hundred entities are all on screen that is where most beads are.

Gestures: drag turns the picture; Shift-drag or the secondary button pans; trackpad scroll pans and
⌘/⌥-scroll zooms, a mouse wheel zooms, a pinch zooms — always toward the pointer, so what is under it
stays under it; dragging a sphere moves and parks it; click selects, double-click centers the camera
on an entity; arrow keys turn, `F` fits, Escape clears the selection. Selecting from the list or from
a relation row in the inspector turns the camera to put the entity in the middle — a click on the
picture, which already has it in view, does not. The picture turns slowly on its own until first
touched (the depth cue that needs no explanation), and can be set turning again from the controls.

**Captions are rationed on large graphs.** A sphere is a few points across and the name under it is
closer to 100×40, so past a few dozen entities labelling everything is a wall of overlapping text.
`KnowledgeGraphLabels` (`declutterAbove = 60`) hands captions out greedily in importance order — the
selection's neighbors first, then the half of the picture nearer the reader than the pivot before the
half behind it, then degree, then observation count, then name for a deterministic tie-break — and
refuses one that would land within a caption's width of a label already placed, using a uniform grid
at exactly that spacing so the check stays O(1) per node. What comes out is one name per patch of the
picture, on the most connected node in front. The rule works in **screen** points, so zooming in
spreads nodes past the spacing and more names appear: the reader's zoom is the level-of-detail
control. The selected and hovered entities are always captioned and displace their neighbors, since
those are the two the reader is actually asking about.

**Group captions** are what the zoomed-out end of that rule leaves room for. The trigger is the
rationing pass's own answer rather than a proxy for it: the frame runs `visible` once unaided, and if
it could keep a name on fewer than a **third of the entities on screen** (`groupCaptionNamedShare`),
the picture is mostly anonymous beads and each community gets one caption at its projected centroid,
named for its **hub**, the highest-degree member (the same "the landmark is what everything points at"
reasoning the label ranking already uses). Measuring that instead of inferring it from the drawn
radius matters, because how many names fit depends on how tightly a particular graph clumps and not
only on how far out the camera is: this project's own 368-entity graph, fitted to the window, draws
~6.5 pt beads — roomy, by a radius test — and still keeps only 35 names. They are placed by
`KnowledgeGraphLabels.visible` first, and their accepted centers are then passed back in as `reserved`
for the per-node pass, so the two kinds of text are laid out by *one* rule run twice rather than by two
rules that have to agree; when no caption lands, which is the common case, the unaided pass *is* the
answer and nothing is run twice. A hub whose community got a caption drops out of the per-node pass,
since its name is already on screen in larger type and printing it twice sends the reader looking for
a second entity that does not exist — unless it is the selection or the hover, which is answered where
it was asked. Zooming in shrinks the group captions out and lets names take over,
because zooming in is exactly what makes the names fit. They are suppressed entirely while hop focus
is on, since what is left on screen then is a neighborhood cut *across* communities, and captioning
the fragments would name clusters that are mostly not being drawn.

**Hop focus** is the one control in the viewer that removes rather than dims. The toolbar menu (and
the `1`/`2`/`3` keys, `0` for the whole graph) limits the picture to what is within that many
relations of the selection: a BFS over the adjacency, everything outside the ball omitted from the
frame entirely, and an edge emitted only when both its ends survived. It is also what picking and the
label candidates are gated on, so you can never select something you cannot see, and the bounds are
refit over the survivors so the camera lands on the neighborhood. That refit deliberately clears the
"the reader has taken over the framing" flag: removing nine tenths of the graph is not a camera move
the reader made, and leaving them zoomed into empty space would be the wrong kind of faithfulness. The
count that is being withheld is shown in the picture's corner ("2 hops · 41 of 365 shown"), because a
view that has quietly dropped most of the graph has to say so or the neighborhood reads as the whole
thing. Clearing the selection restores everything without forgetting the chosen hop count.

The filter field matches **names and types only**, not observation text — the snapshot carries
counts, not text. `nucleic_knowledge_search` is still the thing that reads observations. In the
picture, filtered-out nodes are dimmed rather than removed, so typing never reshuffles the layout —
that division is deliberate: the filter answers "where is this among everything else", which needs
the rest of the shape kept, and hop focus answers "show me only this", which needs it gone.

**Reads.** Two methods on `KnowledgeStore` that the tools don't need and don't have:
`graphSnapshot(limit:)` (every entity and the relations between them, one read transaction, capped
at 500 most-recently-updated with `isTruncated` when it bites — edges whose other end was cut are
dropped, so the canvas never draws a dangling arrow) and `entityRecord(name:)` (one entity with its
observations, both relation directions, anchors, **and `created_by_session` on each**). The wire
types in `KnowledgeTypes.swift` are untouched; these are separate read models and are never
serialized.

**Writes.** The inspector exposes the full edit vocabulary — one control per `KnowledgeEditOperation`
case, plus adds:

| In the window | Operation |
| --- | --- |
| Name field → *Rename* | `.renameEntity` |
| Type field / menu → *Set Type* | `.setEntityType` |
| Observation pencil | `.updateObservation` |
| Observation trash | `.deleteObservation` |
| Relation trash | `.deleteRelation` |
| Anchor trash | `.removeAnchor` |
| Anchor path field → *Anchor* | `.addAnchor` |
| Merge arrows in the header → the merge sheet | `.mergeEntities` (§5.2) |
| Trash in the header, behind a confirmation | `.deleteEntity` (it cascades — §5.2) |
| *Add* an observation / *Link* a relation / *New Entity* | `KnowledgeAddRequest` |

They go through the same `KnowledgeStore` methods the tools call, so the UI cannot develop its own
idea of what "delete" means. Because `edit` is per-operation and never abandons a batch (§5.2), the
status bar renders the per-operation outcomes rather than a single ok/fail.

**Naming an entity is a search, not a spelling test.** The two fields that name an entity *other*
than the selected one — the far end of a new relation, and a merge target — are
`KnowledgeEntitySearchField`: they rank the graph's own names under the cursor (exact, then prefix,
then substring, then a type match; better-connected first within a tier) and say which entity the
text currently means, or that it is about to create one. This matters because names fold
case-insensitively: a typo doesn't collide loudly, it quietly conjures a second entity meaning the
same thing as the first — the very duplication `merge_entities` then has to undo. The merge sheet
takes only existing entities, since creating one to merge into would be a rename with extra steps.
Suggestions are shown on text, deliberately **not** gated on focus: a list that vanishes on the
mouse-down of the click meant to choose from it is the classic way this control breaks.

**Relation types come from a menu.** `KnowledgeRelationVocabulary` offers the types this graph
already uses first, then a short starter set, then *Custom…* — the same reasoning one level up, since
a hand-typed type is how a graph ends up with `depends_on`, `dependsOn` and `depends on` as three
unrelated kinds of edge. Menu entries are pretty-printed (`depends_on` → "depends on") with casing
that means something left alone (`HTTP_route` → "HTTP route"), but the **raw** string is what is
stored — the label is display only. Under the form, the pending edge is spelled out as a sentence
(`MergeQueue depends on WorktreeStore`), because which way round a relation points is the one thing
about it that is easy to get backwards and invisible afterwards. The type and direction survive a
*Link*; only the far end clears, since linking several entities with one verb is the common case.

**Viewer writes carry no session.** They are made with `sessionID: nil`, which §2 already defines as
"written outside a session" — which is exactly what a person clicking a trash can is. The inspector
labels such rows *manual edit* next to the ones that name a chat.
