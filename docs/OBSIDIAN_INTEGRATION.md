# Nucleic — Obsidian Integration Guide

> **Status: shipped, desktop-only.** The user-facing companion to
> [OBSIDIAN.md](OBSIDIAN.md), which documents the implementation. The UI is
> [`ObsidianSettingsTab.swift`](../Sources/NucleicApp/ObsidianSettingsTab.swift); the subsystem is
> [`Sources/NucleicCore/Obsidian/`](../Sources/NucleicCore/Obsidian). When this doc and the
> implementation disagree, the implementation wins.

Nucleic can connect its agents to a local Obsidian vault through a safe, permission-gated set of
tools. Agents can find and read the notes you already use for specifications, meetings, and
decisions; with your approval, they can also create or change notes. Separately, Nucleic can mirror
the current project's durable knowledge graph into the vault as ordinary linked Markdown notes
that you can read and correct. The integration is local-only and desktop-only: there is no Nucleic
Obsidian cloud service. This describes the vault connection itself; how a selected agent backend
handles tool results is a separate concern.

## 1. The two sides of the integration

The integration solves two related problems:

1. **Your vault can brief an agent.** The thirteen `obsidian_*` tools let an agent inspect the
   selected vault on demand. Vault notes are not silently copied into every prompt; the agent lists,
   searches, and reads only when the task calls for them.
2. **The agent's durable project knowledge can become your wiki.** Knowledge-graph sync writes the
   current project's accumulated components, decisions, gotchas, conventions, and relationships to
   a folder in the vault. Changes made there can flow back into Nucleic.

These sides are independent. You can use the vault tools without enabling knowledge sync, or sync
the knowledge graph without treating the rest of the vault as agent-maintained content.

## 2. How the connection works

Nucleic chooses the strongest honest way to perform each operation. The optional first-party
**Nucleic Bridge** community plugin provides the full experience, but the useful basics continue to
work when the plugin or Obsidian itself is unavailable.

| Capability tier | What it uses | What remains available |
| --- | --- | --- |
| **Nucleic Bridge** | The bundled community plugin, Obsidian's local CLI, and Obsidian's own APIs | All supported note, search, graph, command, plugin, and live-event operations. |
| **Obsidian CLI** | Obsidian's local CLI without a usable bridge | Built-in CLI operations plus ordinary vault-file reads and writes. Daily-note append/prepend and template insertion work here. |
| **Vault file access** | The vault path from Obsidian's local registry | UTF-8 listing, reading, text search, create/overwrite/append/prepend, safe etag checks, and move-to-trash deletion. Obsidian does not need to be open. |
| **None** | No selected vault or no usable local capability | No vault operation. Status explains what must be configured. |

Only the bridge supplies live vault events. It is also the only tier that understands several
operations whose meaning depends on Obsidian itself: structured patches, link-preserving moves,
tag and property search, a complete graph query, permanent deletion, and plugin settings.

Fallback is deliberately conservative. Nucleic does not turn a tag search into a substring search,
rename a file while leaving its wikilinks broken, or overwrite after an edit conflict. If the
bridge is required to preserve the requested semantics, the operation is refused with an
explanation instead of being approximated.

### What happens when a piece is missing

- **Obsidian is closed, but its vault registry is readable:** Nucleic connects through vault file
  access. Basic note work and knowledge sync continue; live events and Obsidian-aware operations do
  not.
- **The CLI is missing or cannot run, but the vault is registered:** the same vault-file fallback
  remains available. If no vault can be discovered either, the pane reports **Obsidian CLI
  unavailable** or **Obsidian is not running** instead.
- **The CLI works but the bridge is not installed or enabled:** the pane reports **Connected via
  Obsidian CLI**. Built-in CLI and file operations remain available, but there are no live events or
  bridge-only semantics.
- **The bridge is installed and loaded:** the pane reports **Connected via Nucleic Bridge**, with
  bridge and Obsidian versions when known.
- **Obsidian is in Restricted Mode:** Nucleic reports **Restricted mode** rather than quietly
  pretending the bridge is absent. Trust and enable community plugins in Obsidian before the bridge
  can run.
- **The installed bridge is too old:** Nucleic reports the found version and the minimum compatible
  version, and asks for an update.
- **The integration is disabled or no vault is selected:** agents created in that state do not see
  the `obsidian_*` tool family at all.

## 3. Setup

Open **Nucleic Settings → Connectivity → Obsidian**. There is no separate onboarding wizard; this
pane is the integration's control center.

### 3.1 Enable and select a vault

1. Open the desired vault in Obsidian at least once so it appears in Obsidian's local vault
   registry.
2. Turn on **Enable Obsidian integration**.
3. Select **Refresh vaults**, then choose a **Default vault**.

The picker shows a vault's familiar name and path, but Nucleic stores Obsidian's stable, opaque
vault ID. This avoids treating a display name as identity.

If the picker is empty, open the vault in Obsidian and refresh again. Disabling the integration does
more than pause sync: new agent sessions are created without any Obsidian tools.

### 3.2 Configure the CLI if needed

Normally, leave **Obsidian executable path (optional)** blank. Nucleic checks the usual installer
locations and then the current `PATH`. Use the override only if your Obsidian CLI lives somewhere
else, then refresh the connection.

Two version numbers apply to different parts of setup:

- The Nucleic Bridge manifest requires **Obsidian 1.12.2 or later** for the plugin to load.
- Nucleic's bridge installation and enablement flow uses Obsidian's local CLI, which ships in
  **Obsidian 1.12.7 or later**.

For the smooth one-click setup, use 1.12.7 or newer. The lower number is the plugin API's load
floor, not a promise that older Obsidian builds have the installer CLI.

### 3.3 Install or update Nucleic Bridge

In **Nucleic Bridge**, choose **Install Bridge** or **Update Bridge**. Nucleic installs the
first-party plugin files bundled inside `Nucleic.app` into the selected vault.

The installer stages and swaps the plugin atomically, validates that it is replacing Nucleic
Bridge rather than an unrelated plugin, and preserves the bridge's existing settings. If automatic
enablement cannot run, the files are still installed and the pane asks you to enable **Nucleic
Bridge** manually under Obsidian's **Community Plugins** settings.

Restricted Mode and Nucleic's approval prompts are different decisions. Leaving Restricted Mode
allows Obsidian to load community-plugin code. Nucleic's prompts decide whether a particular agent
operation may run.

### 3.4 Read the connection line

| Status | Meaning |
| --- | --- |
| **Unconfigured** | The integration has not established a configured connection. Check the toggle and vault selection. |
| **Connecting to Obsidian…** | Nucleic is refreshing vault discovery and probing the available tier. |
| **Connected via Nucleic Bridge** | Full bridge capabilities and live events are available. |
| **Connected via Obsidian CLI** | Obsidian's local CLI works, but no compatible loaded bridge answered. |
| **Connected via vault file access** | Nucleic knows the vault path and can perform safe file operations without a live CLI. |
| **Connected via no available capability** | No vault operation can currently be routed. |
| **Obsidian is not running** | Open Obsidian and refresh the pane. |
| **Obsidian CLI unavailable** | Install Obsidian 1.12.7+, correct the optional executable path, and refresh. |
| **Restricted mode** | Obsidian is refusing to run the installed community plugin. Resolve its trust prompt. |
| **Bridge … is incompatible** | Update the selected vault's bridge to at least the version named in the status hint. |

## 4. What agents can do in the vault

The thirteen tools are exposed as one vault capability. Their approval tiers form a user-facing
safety contract: inspection is quiet, ordinary changes are visible and can be trusted by rule, and
irreversible or code-executing actions require a fresh decision every time.

### 4.1 Six unattended, read-only tools

| Tool | Purpose |
| --- | --- |
| `obsidian_status` | Inspect connection state, capability tier, known vaults, and the selected vault. |
| `obsidian_list` | List vaults, notes, folders, canvases, templates, commands, or plugins. |
| `obsidian_read` | Read one note or canvas and return an etag for a later safe edit. |
| `obsidian_search` | Search text, or at the bridge tier search tags and frontmatter properties. |
| `obsidian_graph` | Inspect links, backlinks, unresolved links, orphans, outlines, tags, or the whole graph where supported. |
| `obsidian_watch` | Subscribe or unsubscribe to filtered live vault events. |

These tools do not change the vault and run unattended. Agents are instructed to list before
guessing paths, which makes a wrong-vault or wrong-folder assumption easier to catch.

### 4.2 Five mutations that ask for approval

| Tool | Purpose |
| --- | --- |
| `obsidian_write` | Create, overwrite, append to, or prepend to a note. It also supports daily-note and template flows. |
| `obsidian_patch` | Make a structured change to a heading, block, or frontmatter field through the bridge. |
| `obsidian_move` | Move or rename a note while Obsidian updates links through the bridge. |
| `obsidian_delete` | Move a note to trash by default. Permanent deletion is elevated to the one-off tier below. |
| `obsidian_open` | Bring Obsidian or a particular note to the front. |

Ordinary calls to these tools show an approval prompt, and **Allow Always** is available. A
remembered grant can be useful for a narrow, repetitive workflow such as appending to one work-log
note. Read the path and operation on the prompt before granting it broadly.

A trashed note is recoverable and a normal note write is scoped to the selected vault, so those
actions can be remembered. The higher-blast-radius cases cannot.

### 4.3 Always-one-off decisions

The following actions always show a new prompt. They cannot be auto-approved, answered by a
remembered rule, or granted with **Allow Always**:

- executing an Obsidian command with `obsidian_command`;
- any call to `obsidian_plugins`, including plugin lifecycle, Restricted Mode, and plugin-settings
  operations;
- `obsidian_delete` with permanent deletion requested.

Use `obsidian_list` for unattended command or plugin inventory. Executing an Obsidian command can
trigger arbitrary app behavior, permanent deletion is not recoverable, and an installed or enabled
plugin runs third-party code on the Mac outside Nucleic's sandbox. Those differences are why these
decisions are intentionally not rememberable.

### 4.4 Safe edits, daily notes, templates, and watches

An `obsidian_read` result includes an **etag**, a fingerprint of the exact content the agent read.
When the agent supplies it with a mutation, a stale edit fails if you changed the note in the
meantime. The agent must re-read and reconcile instead of clobbering your newer version.

`obsidian_write` can append or prepend to the configured daily note and can ask Obsidian to insert
a named template. Daily-note writes use Obsidian's built-in CLI and are append/prepend only; they do
not create or overwrite an arbitrary daily-note version.

`obsidian_watch` is the live handoff mechanism. A subscription can filter by path prefix and event
type. Vault changes then arrive as new turns in the running session, with a visible Obsidian note in
the transcript. A session may have at most five subscriptions, and each event says whether the
change originated with a person or with Nucleic's bridge. Watches require the bridge and a running
session; they are not a background automation service after that session shuts down.

## 5. Safety model

- **Local transport.** Vault discovery, CLI requests, direct file access, bridge events, and
  knowledge sync stay on the machine. The bridge binds its event channel only to the loopback
  address; there is no remote listener or Nucleic Obsidian cloud endpoint.
- **Runtime authentication.** The event channel uses a strong secret token. Nucleic does not put
  that token in its settings, project data, sync state, UI, or logs. The bridge retains it in
  Obsidian's own secret storage so it can authenticate the local channel, and Nucleic receives it
  only as runtime connection state.
- **Protected vault internals.** General note and file tools cannot read or write `.obsidian` or
  `.trash`. The one named exception is an installed plugin's `data.json` settings file, reachable
  only through the always-prompted plugin-settings operation. This wall matters because changing
  an enabled plugin's code under `.obsidian` is a code-execution path, not merely a configuration
  edit.
- **Recoverable fallback deletion.** Direct-file deletion only moves a note into the vault's
  `.trash`. Permanent deletion exists only through the live bridge and always needs one-off
  approval.
- **Contained paths.** Vault-relative paths are normalized and checked again after symlink
  resolution. Absolute paths, parent traversal, and paths that escape the selected vault are
  refused.
- **A small, auditable plugin.** Nucleic Bridge is headless, desktop-only, and open-source in this
  repository. It adds no ribbon icon, settings tab, or remote service. Its shipped files are built
  with Nucleic and installed from the trusted copy bundled inside `Nucleic.app`.

## 6. Knowledge-graph sync

Knowledge-graph sync is the integration's main quality-of-life feature: it turns the understanding
agents accumulate into a living project wiki in the tool where you already think.

### 6.1 What the project knowledge graph is

Each Nucleic project has a durable graph outside the repository. Agents maintain it through the
`nucleic_knowledge_search`, `nucleic_knowledge_get`, `nucleic_knowledge_add`, and
`nucleic_knowledge_edit` tools. It records named entities such as components, decisions, gotchas,
conventions, and features, along with atomic observations, directed relations, and source-file
anchors.

A digest of this graph is included in the context for project-backed agent sessions. What one agent
learns and records can therefore brief a later session without requiring you to replay an old
transcript.

### 6.2 What appears in the vault

Enable **Sync this project's knowledge graph** in the Obsidian settings pane and choose a **Vault
folder**. The default is `Nucleic`.

```text
<vault>/Nucleic/
├── _Index.md                  # generated index grouped by entity type
├── <entity>.md                # one ordinary Markdown note per graph entity
└── Conflicts/
    ├── <losing-version>.md
    └── Deleted/
        └── <preserved-note>.md
```

Each entity note has Nucleic-owned identity and timestamp frontmatter, a `#` heading, observations
as bullets, relations as real `[[wikilinks]]`, incoming relations, and source anchors. Because the
relations are genuine wikilinks, Obsidian's graph view and backlinks work without a custom viewer.
`_Index.md` is generated and manual changes to it are overwritten.

Frontmatter that Nucleic does not own is preserved verbatim. Your `tags`, `aliases`, `cssclasses`,
Dataview fields, and other vault conventions survive a round trip.

### 6.3 It is genuinely two-way

The notes are not a read-only export. Editing an observation bullet in Obsidian changes the graph;
adding a plain bullet creates an observation; deleting an observation bullet retracts it; and
changing `nucleic_name` together with the matching `#` heading renames the entity while keeping its
stable identity. A correction you make in Obsidian becomes the fact a later agent session reads
from the graph.

Sync runs:

- immediately when the service starts, including after you enable it;
- about two seconds after a user-originated vault edit when the bridge event channel is available;
- every 120 seconds as a safety net, which is the automatic path when live bridge events are not
  available;
- whenever you choose **Sync Now**.

Only the **current project** syncs. Switching projects stops the old project's service and starts
the selected project's service, so the timer and vault watch follow the project you are actively
using.

### 6.4 Conflicts preserve both sides

Sync compares the last shared version with the current graph and vault note. If both changed, the
newer side wins by note modification time versus graph update time; ties go to Nucleic. The losing
version is archived under `Conflicts/` before the winner is made canonical. To keep a stuck conflict
from growing the vault without bound, duplicate content is archived only once and distinct conflict
copies are capped at five per entity per hour; reaching that cap is reported as an error on the
sync pass that hit it.

If an entity is deleted from the graph while its exported note still exists, the user's note is
preserved under `Conflicts/Deleted/` rather than destroyed. Conversely, deleting a canonical entity
note in Obsidian can delete the graph entity when the graph has not independently changed. If that
intent is ambiguous, Nucleic re-exports the note instead of guessing.

Conflict counts and errors appear only in **Settings → Connectivity → Obsidian**, and only for the
last pass you started with **Sync Now** — automatic passes reconcile silently without publishing a
summary there. There is no system notification, badge, or transcript alert for a knowledge-sync
conflict, so after a large batch of vault edits, choose **Sync Now** and read the result.

### 6.5 Editing rules that keep sync predictable

- Keep each exported observation's `<!--o:id-->` marker attached to its bullet. Edit the text
  before the marker to correct the existing fact.
- Add a plain `- ` bullet without a marker to create a new observation. Nucleic assigns an ID on
  the next export.
- Delete the entire observation bullet to retract that fact. Removing only its marker can look
  like deleting one observation and adding another.
- Rename an entity by editing `nucleic_name` in the frontmatter and the `#` heading to the same
  new name. The parser requires the heading to match `nucleic_name`, so changing only one of them
  makes the note unreadable: that pass reports an error and leaves the entity untouched.
- Keep the sections in their generated order: `Observations`, `Relations`, `Incoming
  (read-only)`, then `Anchors`. Do not reflow a data bullet across physical lines.
- Treat `Incoming (read-only)` as a projection. Editing it does not add or remove a graph edge.
- In `Relations`, point wikilinks at existing exported entity notes. An unresolved `[[wikilink]]`
  is refused, and Nucleic keeps the entity's existing relations rather than interpreting the typo
  as a request to delete edges.
- Leave `nucleic_uid`, `created`, and `updated` in place. Add your own frontmatter freely.

## 7. Workflow recipes

### Use the vault as an agent briefing room

Keep product specifications, meeting notes, research, and human decisions in the vault. Ask the
agent to list and search before reading the few notes relevant to its task. This gives it current
context without pasting long documents into chat or injecting the whole vault into every session.

### Treat the knowledge graph as a living project wiki

Enable sync to make the agent-maintained graph readable in Obsidian. Follow a component's
wikilinks, use backlinks to see what depends on it, add your own aliases and tags, and correct stale
observations in place. After sync, the next project session is briefed from the corrected graph.

### Capture findings and work logs

Have an agent append a concise finding, decision summary, or work-log entry to a designated note or
today's daily note. For a stable recurring destination, a narrowly scoped **Allow Always** rule can
remove repeated prompts while keeping broader vault changes gated.

### Hand work to a running session from an inbox note

Ask the agent to watch a dedicated inbox path. Saving that note in Obsidian wakes the session with
the matching event as a fresh turn. Keep the filter narrow, unsubscribe when finished, and remember
that this requires Nucleic Bridge plus a still-running session.

### Review agent activity through approvals

Read the operation and path shown on a mutation prompt. Grant **Allow Always** when the destination
and repeated action are genuinely predictable, such as appending to one log. Prefer one-time
approval for unfamiliar or broad note changes. Nucleic never offers a remembered grant for command
execution, permanent deletion, or anything in the plugin tool.

## 8. Limitations

- The integration is desktop/macOS only. Nucleic Bridge is marked desktop-only and does not run in
  Obsidian mobile.
- The bridge plugin loads on Obsidian 1.12.2+, while Nucleic's CLI-driven install and enable flow
  requires Obsidian 1.12.7+.
- Live events, watches, structured patches, link-aware moves, tag/property search, complete graph
  queries, permanent deletion, and plugin settings require a compatible loaded bridge.
- The fallback tiers intentionally refuse operations they cannot perform with the same semantics.
- Knowledge sync covers the project knowledge graph only. It does not export transcripts,
  arbitrary session state, or the rest of Nucleic's app data.
- Only the current project syncs; changing projects moves the active sync service.
- Knowledge-sync conflicts are reported only in the Obsidian settings pane, and only for a pass
  started with **Sync Now**.
- Without bridge events, automatic sync relies on the 120-second timer or **Sync Now**.
- Daily-note writes use Obsidian's built-in CLI and support append/prepend only. Template insertion
  also requires the built-in CLI.
- Vault content is available to an agent through explicit tool calls; it is not automatically
  injected into the agent's context.

For the subsystem architecture, wire protocol, exact tool schemas, and troubleshooting checklist,
continue with [OBSIDIAN.md](OBSIDIAN.md). For the graph's storage and agent contract, see
[KNOWLEDGE_GRAPH.md](KNOWLEDGE_GRAPH.md).
