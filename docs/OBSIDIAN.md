# Nucleic — Obsidian integration

> **Status: local and desktop-only.** The integration is a host-side manager plus the first-party
> Nucleic Bridge plugin. It has no remote Obsidian service. The manager owns vault selection,
> capability probing, fallback, event reconnect/replay, and the per-session tool handlers. When a
> session is not wired with those handlers, it sees none of the `obsidian_*` tools. When this doc
> and the implementation disagree, the implementation wins. For the user-facing guide, see
> [OBSIDIAN_INTEGRATION.md](OBSIDIAN_INTEGRATION.md).

## 1. Overview and architecture

The agent reaches a selected vault through the Nucleic MCP server. Every path supplied to a tool is
vault-relative; the manager chooses the strongest available tier for the operation.

```text
  Claude / Codex agent
          │  obsidian_* MCP call
          ▼
  MCPApprovalServer ── per-tool approval ──► session backend
          │  ObsidianToolHandlers
          ▼
  ObsidianManager
      ├── Bridge tier ── obsidian CLI ── Nucleic Bridge plugin ── Obsidian API
      │                                      │
      │                                      └─ loopback WebSocket events ─┐
      │                                                                  ▼
      ├── Built-in CLI tier ── obsidian CLI built-in verbs          manager/watch
      ├── File tier ── ObsidianVaultFiles ── selected vault on disk
      └── None ── denied/failed operation
```

The bridge registers JSON CLI verbs for notes, discovery, workspace, commands, plugins, and
events. The event hub is a separate loopback WebSocket: the CLI returns its ephemeral port and
runtime token, then the manager maintains the connection, replays gaps, and emits a resync signal
when a plugin reload changes the `bootId`. Bridge responses are `{ok:true,data}` or
`{ok:false,error:{code,message,details}}`; stable error codes include `NOT_FOUND`, `CONFLICT`,
`RESTRICTED`, `UNSUPPORTED`, `INVALID_ARGS`, and `INTERNAL`. The bundled bridge version and the
host's minimum compatible bridge version are both `0.1.0`.

### The four-tier ladder

| Tier | Requires | Can do | Cannot do / closed-app behavior |
| --- | --- | --- | --- |
| **Bridge** (`bridge`) | Obsidian running, the compatible Nucleic Bridge loaded, and the local CLI | Bridge note metadata, structured note patches, link-aware moves, permanent delete, Obsidian search/graph/workspace operations, event watching, command discovery/execution, and plugin discovery/settings; the manager also uses ordinary CLI/file fallbacks where the bridge reports `UNSUPPORTED`. | It is not the closed-app contract. Bridge-only operations need a live plugin and Obsidian API. A non-`UNSUPPORTED` bridge error is surfaced rather than silently bypassed. |
| **Built-in CLI** (`builtinCLI`) | Obsidian running with its local CLI, but no usable Nucleic Bridge | Obsidian built-in search, graph subqueries, workspace open, command operations, plugin lifecycle operations, and daily/template writes; ordinary note listing, reading, writing, and trashing use the contained file layer. | No bridge event watch, structured patch, link-aware move, plugin settings, complete graph operation, or permanent delete. It is not guaranteed to work with Obsidian closed. |
| **File access** (`fileAccess`) | A vault discovered from Obsidian's local registry; no live CLI is required | Direct UTF-8 list/read/search, atomic create/overwrite/append/prepend, optimistic SHA-256 checks, and move-to-`.trash` deletion. | No Obsidian API semantics: no metadata graph, workspace, commands, plugin management, watch, structured patch, link-aware move, or permanent delete. **This is the only tier intended to work with Obsidian closed.** |
| **None** (`none`) | Integration disabled, no selected vault, or no usable capability | `obsidian_status` can explain the state. | Vault operations are denied. Status also reports `unconfigured`, `cliUnavailable`, `obsidianNotRunning`, `restricted`, or `incompatibleBridge` when applicable. |

The manager probes the CLI and bridge once started, selects the first usable tier, and only drops
from bridge to a lower implementation for a bridge `UNSUPPORTED` response. A selected vault is
still required for all operations except vault discovery/status. The six read/watch tools are
pre-allowed for Claude; mutation and extension operations go through the approval path described
in §4.

### Keeping the tier current

The tier is not a launch-time snapshot. Nucleic re-probes when Obsidian itself launches or quits
(`AppBootstrap.observeObsidianRunState`, filtered to the `md.obsidian` bundle ID), when the
Obsidian Settings pane appears, when **Refresh Status** is pressed there, and on every
`obsidian_status` call — so starting Obsidian after Nucleic promotes `fileAccess` to `bridge`, and
quitting it demotes `bridge` back down, without the user touching anything.

Two refresh paths exist and are not interchangeable:

- `AppStore.refreshObsidianTier()` re-runs the ladder in place. The last resolved state stays
  published until the new one lands, so nothing observes an intermediate `connecting`/`unconfigured`
  tier — which a concurrent tool call would read as "no capability" and refuse a live bridge verb
  on. Use this whenever only *Obsidian's* availability may have changed.
- `AppStore.refreshObsidianConnection()` is a full `stop()`/`start()`, for when the probe's own
  inputs changed (vault selection, CLI path override, bridge install). It re-resolves the executable
  but parks the state at `unconfigured` and resets the event-sequence tracker, costing `obsidian_watch`
  subscribers the resync signal for the gap.

Because `didLaunchApplication` fires before Obsidian has opened the vault and loaded the plugin, the
launch path probes on a short ladder (2s, 3s, 5s, 10s) and stops as soon as the bridge answers. A
vault with no bridge installed, or one in restricted mode, simply settles on its real tier.

## 2. Requirements

- Use the **Obsidian desktop installer, version 1.12.7 or newer**. The Settings pane calls this
  out as the requirement for the installer-provided CLI, bridge installation, and enablement.
- The bundled plugin is desktop-only (`isDesktopOnly: true`) and declares
  `minAppVersion: 1.12.2`. Its bridge wire `apiVersion` is `1`; the current bundled plugin package
  version is `0.1.0`.
- On macOS, Nucleic reads the vault registry from:

  ```text
  ~/Library/Application Support/obsidian/obsidian.json
  ```

  Vault identity is the opaque ID in that file, not the display name. Open a vault in Obsidian at
  least once so it appears in the registry.
- With no CLI override, Nucleic checks `/usr/local/bin/obsidian`, then
  `/opt/homebrew/bin/obsidian`, then runs `/usr/bin/env obsidian`. Settings can provide an
  executable override. CLI arguments are passed as distinct argv elements; they are never parsed
  by a shell.
- The installer writes the bundled `manifest.json`, `main.js`, and `styles.css` to
  `<vault>/.obsidian/plugins/nucleic-bridge/`. It preserves the bridge's existing `data.json` and
  replaces the plugin directory atomically. The vault and plugin path must remain inside the
  selected vault after symlink resolution.

## 3. Setup

1. Install or update Obsidian desktop to 1.12.7+, open the vault, and leave it in the local
   registry. In Nucleic, open **Settings → Connectivity → Obsidian**.
2. Turn on **Enable Obsidian integration**, then select **Refresh vaults**. Choose the vault by its
   stable ID in the **Default vault** picker; the UI shows its name and path for recognition, but
   the stored identity is the ID. An optional CLI executable path can be supplied in the CLI
   section; leave it blank for the normal installer locations/PATH lookup.
3. In **Nucleic Bridge**, click **Install Bridge** (or **Update Bridge**). Nucleic stages and
   atomically installs the trusted bundle into the selected vault. If the CLI can reach Obsidian,
   it also asks Obsidian to enable `nucleic-bridge`. If that enablement cannot run, open Obsidian's
   Community Plugins settings and enable **Nucleic Bridge** manually.
4. Handle Obsidian's trust prompt in Obsidian itself. Restricted Mode prevents community plugins
   from running, so copying the files alone does not load the bridge. Choose the Obsidian option
   that trusts/enables community plugins, then enable or reload Nucleic Bridge. This is an Obsidian
   code-execution trust decision, separate from Nucleic's per-tool approval decisions; it does not
   give Nucleic access outside the selected vault.
5. Confirm the connection row reports **Connected via Nucleic Bridge**. If only the local CLI is
   available it reports the built-in CLI tier; if the CLI is unavailable but the vault is known,
   it can still use file access. The `obsidian_status` tool exposes the same tier and selected
   vault to the agent.
6. For project knowledge sync, turn on **Sync this project's knowledge graph**, choose a vault
   folder (default `Nucleic`), and use **Sync Now** for the first export. Project-level settings
   may override the vault ID and sync folder; the ID remains the stable registry key.

## 4. MCP tools and approval tiers

All thirteen tools are registered as one per-session capability. Paths should be discovered with
`obsidian_list` before they are guessed. `if_match` accepts the bare SHA-256 etag returned by
`obsidian_read`; ordinary note writes, patches, moves, and deletes honor it where applicable, and
a failed check is a conflict rather than an overwrite. The approval labels below are the runtime
policy, not the Obsidian Restricted Mode prompt.

| Tool | What it does | Approval tier |
| --- | --- | --- |
| `obsidian_status` | Reports connection state, capability tier, configured vault descriptors, and the selected vault ID. | **Unattended** |
| `obsidian_list` | Lists configured vaults or vault-relative notes, folders, canvases, plugins, commands, and templates; supports recursive/path scopes. | **Unattended** |
| `obsidian_read` | Reads one vault-relative note/canvas, including content, etag, size/mtime, and bridge metadata when available. | **Unattended** |
| `obsidian_search` | Searches notes with `mode=text\|tag\|property`, optionally below a vault-relative path; `limit` defaults to 50 and is capped at 100. | **Unattended** |
| `obsidian_graph` | Reads `kind=graph\|backlinks\|links\|unresolved\|orphans\|outline\|tags` (default `graph`) with an optional vault-relative `path`; note-anchored kinds require a path, while whole-vault/scope projections can omit it. | **Unattended** |
| `obsidian_watch` | Subscribes/unsubscribes to filtered vault events. Up to five subscriptions are active per session; delivered events re-invoke the session as fresh turns. | **Unattended** |
| `obsidian_write` | Creates, overwrites, appends, or prepends note text; can create parent folders and accepts an etag. Daily/template writes route through Obsidian's own `daily:*`/`template:*` verbs rather than bridge note-put. | **Prompt with Allow Always** |
| `obsidian_patch` | Applies a bridge-defined structured patch to a heading, `^block`, or frontmatter field (`replace`, `append`, `prepend`, or `delete`). | **Prompt with Allow Always** |
| `obsidian_move` | Moves/renames a note through Obsidian's link-aware file manager; `if_match` guards the source etag and `create_dirs` can create missing destination folders. | **Prompt with Allow Always** |
| `obsidian_delete` | Moves a note to trash by default; `permanent=true` requests permanent deletion; optional `if_match` guards the current note etag. | **Prompt with Allow Always** for trash; **always prompt** for permanent deletion (one-off, no Allow Always). |
| `obsidian_open` | Opens Obsidian at an optional vault-relative note, in the requested leaf; falls back to the `obsidian://` URL scheme. | **Prompt with Allow Always** |
| `obsidian_command` | Lists available Obsidian commands or executes one by ID. | **Prompt with Allow Always** for listing; **always prompt** for execution (one-off, no Allow Always). |
| `obsidian_plugins` | Lists plugins, changes plugin lifecycle/restricted state, installs/uninstalls/reloads a plugin, or reads/writes plugin settings. `settingsSet` with one `setting` key reads the current `data.json`, merges that key, and writes the merged document; without a key, `value` replaces the whole document. Any plugin `data.json` write is always prompted (one-off; no Allow Always). | **Always prompt** for every action, including list and settings reads (one-off, no Allow Always). |

Bridge replies are bounded before they reach the agent: the manager's agent-facing JSON result is
limited to 64 KiB, and CLI stdout is collected with a 1 MiB safety limit. Bridge note etags are
bare 64-character lowercase SHA-256 hex with no `sha256:` prefix; direct-file responses carry the
same digest format.

## 5. Knowledge-graph sync

Knowledge sync mirrors one project's app-owned knowledge graph into a vault folder. It performs an
initial export, then responds to user-originated vault events after a two-second debounce and also
runs a periodic sync every 120 seconds. Bridge-originated events and recent writes made by the sync
service are ignored, so its own export does not schedule an echo sync.

### Markdown grammar

This is a deliberately narrow dialect, not a general Markdown importer. A note must begin with
frontmatter delimited by `---`; Nucleic owns `nucleic_uid`, `nucleic_name`, optional `type`,
`created`, and `updated`, while unknown frontmatter lines are preserved verbatim rather than
rejected. The H1 and the four data sections must appear in this exact order. Only bullets in the
named sections are data.

```markdown
---
nucleic_uid: 11111111-2222-3333-4444-555555555555
nucleic_name: "Obsidian Bridge"
type: component
created: 2026-08-29T12:00:00Z
updated: 2026-08-29T12:00:00Z
---
# Obsidian Bridge

## Observations
- Uses the local Obsidian CLI. <!--o:42-->
- Publishes vault events over loopback. <!--o:43-->
- A new human observation has no ID until the next export.

## Relations
- depends_on -> [[Obsidian Manager]]
- emits -> [[Vault Event]]

### Incoming (read-only)
- documents <- [[Obsidian Bridge Guide]]

## Anchors
- `obsidian-bridge/src/main.ts` — Registers the bridge plugin and CLI verbs
- `Sources/NucleicCore/Obsidian/ObsidianManager.swift` — Selects the capability tier
```

The rules that matter for round-tripping are:

- `# <nucleic_name>`, `## Observations`, `## Relations`, `### Incoming (read-only)`, and
  `## Anchors` are literal headings in that order. Missing or invalid owned identity fields, or
  missing/reordered sections, makes the note malformed; unknown frontmatter and its ordering are
  preserved rather than rejected.
- An observation is a physical `- ` line under `## Observations`. Exported graph observations end
  with the stable marker ` <!--o:<decimal-id>-->`; preserve that marker when editing an existing
  observation. Unmarked bullets are imported as new observations and receive an ID on re-export.
  Embedded newlines are flattened to ` ⏎ ` for display.
- An outgoing relation is exactly `- <type> -> [[<target-file>]]` under `## Relations`. The target
  is the exported vault filename without `.md`, not an arbitrary display wikilink. Import refuses
  an unresolved target and does not auto-create an entity; it retains the entity's existing
  outgoing relations rather than treating the unresolved note as a deletion statement.
- `### Incoming (read-only)` is rendered from the graph and ignored by the importer. Editing its
  bullets does not create or remove relations.
- An anchor is `- \`<repo-relative-path>\` — <optional detail>` under `## Anchors`. Backticks in
  paths are escaped as `\``.
- Prose, other headings, and general wikilinks outside these forms are ignored. Reflowing the
  generated headings, wrapping a bullet into multiple physical lines, or deleting observation ID
  comments breaks the identity/grammar assumptions and can turn one observation into a delete plus
  add, or make the note fail parsing altogether.
- An unreadable or malformed note is held back only for its own entity, preserving its prior base
  snapshot and graph state while other entities continue syncing.

### Vault layout and conflict policy

For the default folder, the service writes:

```text
<vault>/Nucleic/
├── _Index.md                  # generated type index; manual edits are overwritten
├── <sanitized-entity>.md      # one note per graph entity
└── Conflicts/
    ├── <losing-version>.md
    └── Deleted/
        └── <entity> <timestamp>.md
```

Entity filenames are sanitized and stable; collisions receive a deterministic short hash suffix.
`_Index.md` links each entity filename and groups entries by type. `Conflicts/` and `_Index.md` are
excluded from the import scan. The service keeps a host-side base snapshot containing stable UUID,
filename, content hash, graph timestamp, note mtime, and observation IDs so a restart can match
the same entity without duplicating observations.

When both the graph and the canonical note changed since the base snapshot, the service applies a
last-writer-wins (LWW) rule: it compares the current note mtime with the current graph entity
update time. The newer side wins; the losing rendered/content version is copied to `Conflicts/`,
and the winner is re-exported. Equal timestamps fall to Nucleic. If the note is deleted while the
graph is unchanged, the deletion is applied to the graph. If a graph entity disappears while its
exported note remains, the note is preserved under `Conflicts/Deleted/`. If the note disappears
after the graph changed, the deletion is ambiguous and the note is re-exported. Conflict copies
are rate-limited per entity to five distinct revisions per hour, and identical content is not
archived twice.

Humans may safely edit observation text, add a single-line unmarked observation, change an entity's
name/type, update anchors, and change outgoing relations using the exact grammar above. Keep the
generated identity/timestamp fields and section structure intact. In particular, keep observations
single-line, retain existing `<!--o:id-->` comments, put relations only under `## Relations`, and
leave `Incoming (read-only)` alone. A note with a changed name is imported as an entity rename and
keeps its UUID; a new relation must point at an entity that the sync can resolve by exported
filename.

## 6. Security model

- **Per-tool approvals.** Status, listing, reads, searches, graph queries, and watches are
  unattended. Writes, patches, moves, and opens require approval and may be remembered. Permanent
  deletion, command execution, and every plugin action require a one-off decision; no remembered
  allow is accepted for those calls. These controls are independent of Obsidian's Restricted Mode.
- **Vault containment.** Bridge paths reject absolute paths, backslashes, and `..`. Direct-file
  operations resolve symlinks at the filesystem boundary, verify the nearest existing parent before
  creating directories, and reject escapes. `.obsidian` and `.trash` are protected from general
  direct access; the only direct `.obsidian` settings path allowed by the file layer is
  `.obsidian/plugins/nucleic-bridge/data.json`. Direct deletion always moves to the vault's
  `.trash`; permanent deletion is never available through the file fallback.
- **Known limitations.** Both the Swift file-access tier and the bridge tier use a hardcoded
  protected-root set (`.obsidian` and `.trash`) rather than discovering Obsidian's configured config
  directory. A vault may use a non-default config directory (for example, `.config`), which the
  lexical/path guards on both tiers would not classify as protected. This is defense-in-depth, not a
  live hole: the bridge's note/file verbs resolve through Obsidian's Vault file index, which never
  indexes the config directory regardless of its name, so config-dir writes are unreachable through
  note verbs; any note write remains approval-gated. The bridge could derive its protected set from
  `app.vault.configDir` at each verb call site, but the Swift file-access tier cannot reliably
  discover a custom config directory from the filesystem alone. Default installs (config directory
  `.obsidian`) are fully protected.
- **Trusted installation.** The installer validates the selected vault, rejects a foreign plugin
  directory, stages the three bundled files, validates the staged manifest, and swaps the directory
  atomically. Existing bridge state (`data.json`) is copied forward.
- **Loopback event hub.** The plugin binds an ephemeral WebSocket server explicitly to
  `127.0.0.1`. Its 256-bit bearer token comes from Node's CSPRNG and is held in Obsidian's
  `secretStorage`, disclosed only through the local Obsidian CLI. The server rejects `Origin`
  headers, non-loopback or mismatched `Host` values, and token mismatches; token comparison is
  constant-time. It has no eval, DevTools, or CDP surface. A 1,000-event ring supports replay;
  sequence numbers and `bootId` detect gaps and plugin reloads.
- **No host-side event secret.** The event token is not in `ObsidianSettings`, project settings,
  the app's persisted host façade, sync state, or logs. The event connector also avoids putting the
  token-bearing URL in error/log text. The token does remain in Obsidian's own plugin secret store
  because the running plugin must authenticate its local hub.

## 7. Live smoke checklist

Run this on a real macOS machine with Obsidian desktop and a disposable test vault. Use a test note
such as `Smoke.md` and keep the vault ID from `obsidian_status`.

1. **Prepare the vault.** Open the vault in Obsidian, create `Smoke.md` with a heading and a
   `[[Second]]` link, and confirm the vault appears under **Settings → Connectivity → Obsidian →
   Refresh vaults**. **Expected:** one descriptor with a stable ID, path, and open state appears.
2. **Install the bridge from Settings.** Enable the integration, choose the vault by ID, and click
   **Install Bridge**. **Expected:** the installed version is shown; the three bundled files are
   under `.obsidian/plugins/nucleic-bridge/`; Obsidian enables the plugin or the UI gives the exact
   manual-enable instruction. If Restricted Mode prompts, trust community plugins and enable the
   bridge, then reload it.
3. **Check the running tier.** With Obsidian and the selected vault open, call `obsidian_status`.
   **Expected:** `connection.state` is `connected`, `tier` is `bridge`, the selected vault ID
   matches, and bridge/Obsidian versions are present.
4. **Check the closed-app tier.** Quit Obsidian and call `obsidian_status` again — no manual
   refresh step: quitting re-probes on its own, and `obsidian_status` re-probes as well. If the
   installed CLI still answers while closed, temporarily set the CLI override to a nonexistent
   executable (which re-probes through the full reconnect path), then restore it afterward.
   **Expected:** with the CLI unavailable but the vault registry present, status is `connected` at
   `fileAccess`; `obsidian_read` and `obsidian_write` still operate on disk, while bridge events,
   workspace, graph, commands, and plugin operations are unavailable. This is the only closed-app
   guarantee.
5. **Check that the tier recovers on its own.** Reopen Obsidian and wait a few seconds without
   touching Nucleic. **Expected:** the Settings pane's status row and `obsidian_status` both return
   to `bridge` unprompted — no vault re-selection, no **Install/Update Bridge**, no **Refresh
   Status**. (Pressing **Refresh Status**, or reopening the pane, must reach the same result
   immediately.) This is the regression check for the launch-time-snapshot bug: the tier used to
   stay at `fileAccess` for the rest of the process.
6. **Round-trip note mutations.** With the bridge tier restored, use `obsidian_read`
   on `Smoke.md` and retain its etag; `obsidian_write` a disposable note, read it back, apply an
   `obsidian_patch` to a heading or block, read it again, then `obsidian_move` it to a temporary
   path and back. Approve each mutation. **Expected:** every mutation prompts at the documented
   tier, etags change after content changes, the final content matches, and a bridge move preserves
   inbound Obsidian links.
7. **Search.** Call `obsidian_search` for a distinctive word in `Smoke.md`, first at the vault
   root and then with a path scope. **Expected:** the note and matching line/snippet are returned;
   the scoped call does not return a note outside the prefix.
8. **Watch a human edit.** Subscribe with `obsidian_watch` to `path_prefix: "Smoke.md"` and an
   event type such as `vault:modify`; edit and save the note by hand in Obsidian. **Expected:**
   after the bridge's short coalescing interval, the session receives a fresh watch turn containing
   the path and a `user`-origin event. Unsubscribe afterward.
9. **Exercise plugin inventory and lifecycle.** Call `obsidian_plugins` with `list`, then disable
   and re-enable a disposable installed plugin (or Nucleic Bridge only when you are ready to
   reload it), approving each one-off request. **Expected:** list shows IDs/versions/enabled state;
   disable and enable change that state and each call prompts, including the list call.
10. **First knowledge export.** Add a small test entity/fact to the project's knowledge graph, turn
    on graph sync, choose `Nucleic`, and click **Sync Now**. **Expected:** `Nucleic/<entity>.md` and
    `Nucleic/_Index.md` appear, the note has a UUID and stable observation ID comments, and the sync
    summary reports no errors.
11. **Sync an Obsidian-side edit back.** In the exported entity note, edit one observation while
    retaining its ID comment and add one new single-line unmarked observation; wait for the event
    debounce or click **Sync Now**. **Expected:** the graph contains the edited and new facts, the
    sync report counts the import, and the next export assigns an ID to the new bullet without
    duplicating the existing fact.
12. **Force a conflict.** Stop/disable automatic sync long enough to change an exported note by
    hand and make a different graph observation edit before the next sync, then click **Sync Now**.
    **Expected:** both sides are recognized as changed since the base snapshot; one side wins by
    note mtime versus graph update time, the losing content lands in `Nucleic/Conflicts/`, the
    canonical note/graph agree with the winner, and the conflict is reported. A subsequent sync
    does not import the archived conflict file.

## 8. Troubleshooting

| Symptom | Check |
| --- | --- |
| `cliUnavailable` | Confirm Obsidian desktop is 1.12.7+, run `obsidian version` in the same user environment, inspect the optional executable override, and check `/usr/local/bin/obsidian`, `/opt/homebrew/bin/obsidian`, and PATH resolution. Refresh vault discovery after changing it. |
| `restricted` | In Obsidian, leave Restricted Mode or trust/enable community plugins, enable Nucleic Bridge, and reload/restart Obsidian. Nucleic can copy the plugin while it remains restricted, but the plugin cannot run there. |
| `incompatibleBridge` | Reinstall/update Nucleic Bridge from the selected vault's Settings pane, confirm its `manifest.json` belongs to `nucleic-bridge`, and reload Obsidian. Check the bridge/Obsidian versions returned by `obsidian_status`. |
| Watch is silent | Confirm status is bridge tier, the bridge is loaded in the same vault, the session has an event sink, the subscription path prefix and event type are exact, and no more than five subscriptions are active. Save a real vault edit, allow the 250 ms coalescing window, and refresh/reconnect after a plugin reload. |
| Sync loop suspicion | Check that only the intended sync service/folder is enabled, do not edit `_Index.md` or `Conflicts/`, keep generated observation IDs, and inspect the sync report. Bridge-origin events and recent service-owned writes should be ignored; a user-origin event that keeps retriggering usually indicates malformed/reflowed note grammar or two services sharing a folder. |
| Tier looks stale (e.g. still `fileAccess` with Obsidian open, or still `bridge` after quitting it) | Press **Refresh Status** in the Obsidian Settings pane; the tier should correct immediately. If it does not, the *probe* is genuinely resolving that way rather than the state being stale — check the `cliUnavailable`/`restricted` rows above. If **Refresh Status** fixes it but the automatic re-probe did not, the `md.obsidian` launch/quit observation in `AppBootstrap.observeObsidianRunState` is not firing (see §1 *Keeping the tier current*); a vault that takes longer than the ~20 s launch ladder to load the plugin is the expected benign case. |
